import Foundation

/// Property-list keys used inside Watch Connectivity dictionaries.
public enum WatchTransportKeys {
    public static let schemaVersion = "muesli.schemaVersion"
    public static let payloadType = "muesli.payloadType"
    public static let body = "muesli.body"
}

/// Typed payload identifiers riding inside every envelope.
public enum WatchPayloadType: String, Codable, Sendable, Equatable, CaseIterable {
    case manifest
    /// Accompanies an audio file transfer as its metadata.
    case segmentDescriptor
    case receipt
    case remoteCommand
    case remoteCommandAck
    /// Replaceable readiness state (application context only).
    case phoneAvailability
    case statusUpdate
    case segmentReRequest
    case resultSummary
    case historySync
}

/// The wire envelope. `body` is the JSON encoding of the typed payload.
/// Envelopes convert to and from property-list dictionaries so they can
/// ride `transferUserInfo`, `transferFile` metadata, application context,
/// and `sendMessage` unchanged.
public struct WatchTransportEnvelope: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var type: WatchPayloadType
    public var body: Data

    public init(schemaVersion: Int = WatchSchema.current, type: WatchPayloadType, body: Data) {
        self.schemaVersion = schemaVersion
        self.type = type
        self.body = body
    }

    // MARK: Encoding typed payloads

    public static func encode<T: Encodable>(
        _ payload: T,
        type: WatchPayloadType,
        encoder: JSONEncoder = WatchCoders.encoder
    ) throws -> WatchTransportEnvelope {
        WatchTransportEnvelope(
            type: type,
            body: try encoder.encode(payload)
        )
    }

    public func decode<T: Decodable>(
        _ payloadType: T.Type,
        decoder: JSONDecoder = WatchCoders.decoder
    ) throws -> T {
        try decoder.decode(payloadType, from: body)
    }

    // MARK: Property-list bridging

    public func asDictionary() -> [String: Any] {
        [
            WatchTransportKeys.schemaVersion: schemaVersion,
            WatchTransportKeys.payloadType: type.rawValue,
            WatchTransportKeys.body: body
        ]
    }

    public init?(dictionary: [String: Any]) {
        guard
            let rawVersion = dictionary[WatchTransportKeys.schemaVersion] as? Int,
            let rawType = dictionary[WatchTransportKeys.payloadType] as? String,
            let type = WatchPayloadType(rawValue: rawType),
            let body = dictionary[WatchTransportKeys.body] as? Data
        else {
            return nil
        }
        self.schemaVersion = rawVersion
        self.type = type
        self.body = body
    }
}

/// Shared coders. Dates use `deferredToDate` (numeric reference-interval
/// encoding): deterministic on every Apple platform and lossless, so
/// receipts, manifests, and availability payloads compare exactly equal
/// after a round trip — a property the protocol's idempotency tests rely on.
public enum WatchCoders {
    public static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .deferredToDate
        return encoder
    }()

    public static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .deferredToDate
        return decoder
    }()
}

// MARK: - WatchFastFileFrame

/// Compact zero-base64 binary frame for reachable `WCSession.sendMessageData`
/// fast-path delivery of small audio segments:
///
/// `[4-byte ASCII magic "MWF1"][4-byte big-endian JSON envelope byte length][UTF-8 JSON WatchTransportEnvelope][raw audio file bytes]`
public struct WatchFastFileFrame: Sendable, Equatable {
    /// 4-byte ASCII magic header (`MWF1` = Muesli Watch File v1).
    public static let magic = Data([0x4D, 0x57, 0x46, 0x31])

    /// Maximum raw segment byte count eligible for reachable `sendMessageData`
    /// fast-path delivery (256 KiB ≈ ~60 seconds of 32 kbps AAC-LC).
    public static let maxFastPathSegmentBytes = 256 * 1024

    /// Alias for `maxFastPathSegmentBytes`.
    public static let maxInlineBytes = maxFastPathSegmentBytes

    /// Maximum allowed encoded JSON envelope byte count (64 KiB).
    public static let maxEnvelopeBytes = 64 * 1024

    public var envelope: WatchTransportEnvelope
    public var fileData: Data

    public init(envelope: WatchTransportEnvelope, fileData: Data) {
        self.envelope = envelope
        self.fileData = fileData
    }

    /// Encodes a segment descriptor envelope and raw `.m4a` bytes into a
    /// binary `MWF1` frame suitable for `WCSession.sendMessageData`.
    public static func encode(
        envelope: WatchTransportEnvelope,
        fileData: Data,
        encoder: JSONEncoder = WatchCoders.encoder
    ) throws -> Data {
        guard fileData.count <= maxFastPathSegmentBytes else {
            throw WatchTransportError.payloadTooLarge
        }
        let envelopeData = try encoder.encode(envelope)
        guard
            envelopeData.count <= maxEnvelopeBytes,
            let length = UInt32(exactly: envelopeData.count)
        else {
            throw WatchTransportError.payloadTooLarge
        }

        var frame = Data(capacity: 8 + envelopeData.count + fileData.count)
        frame.append(magic)
        var bigEndianLength = length.bigEndian
        withUnsafeBytes(of: &bigEndianLength) { frame.append(contentsOf: $0) }
        frame.append(envelopeData)
        frame.append(fileData)
        return frame
    }

    /// Decodes an `MWF1` frame back into `(envelope, fileData)`.
    /// Returns `nil` for wrong magic, truncated buffers, invalid lengths,
    /// oversized payloads, or malformed JSON envelopes.
    public static func decode(
        _ data: Data,
        decoder: JSONDecoder = WatchCoders.decoder
    ) -> WatchFastFileFrame? {
        guard data.count >= 8 else { return nil }
        let start = data.startIndex
        let magicEnd = data.index(start, offsetBy: 4)
        guard data[start..<magicEnd] == magic else { return nil }

        let lengthEnd = data.index(magicEnd, offsetBy: 4)
        var rawLength: UInt32 = 0
        for byte in data[magicEnd..<lengthEnd] {
            rawLength = (rawLength << 8) | UInt32(byte)
        }
        let envelopeLength = Int(rawLength)
        guard envelopeLength > 0, envelopeLength <= maxEnvelopeBytes else { return nil }

        let remaining = data.count - 8
        guard envelopeLength <= remaining else { return nil }
        let fileLength = remaining - envelopeLength
        guard fileLength <= maxFastPathSegmentBytes else { return nil }

        let envelopeEnd = data.index(lengthEnd, offsetBy: envelopeLength)
        guard
            let envelope = try? decoder.decode(
                WatchTransportEnvelope.self,
                from: data[lengthEnd..<envelopeEnd]
            )
        else {
            return nil
        }
        return WatchFastFileFrame(
            envelope: envelope,
            fileData: Data(data[envelopeEnd..<data.endIndex])
        )
    }

    /// Encodes a reply `WatchTransportEnvelope` (such as a `WatchTransferReceipt`)
    /// into raw bytes for `WCSession.sendMessageData`'s `replyHandler(Data)`.
    public static func encodeEnvelope(
        _ envelope: WatchTransportEnvelope,
        encoder: JSONEncoder = WatchCoders.encoder
    ) throws -> Data {
        try encoder.encode(envelope)
    }

    /// Decodes raw reply bytes from `WCSession.sendMessageData`'s `replyHandler`
    /// back into a `WatchTransportEnvelope`.
    public static func decodeEnvelope(
        _ data: Data,
        decoder: JSONDecoder = WatchCoders.decoder
    ) -> WatchTransportEnvelope? {
        guard !data.isEmpty else { return nil }
        return try? decoder.decode(WatchTransportEnvelope.self, from: data)
    }
}
