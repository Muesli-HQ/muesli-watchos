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
