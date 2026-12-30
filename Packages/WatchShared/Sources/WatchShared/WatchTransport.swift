import Foundation

/// An audio file payload, expressed as plain data so WatchShared stays
/// platform-neutral. App targets bridge this to real file URLs and
/// `WCSession.transferFile`.
public struct WatchFilePayload: Sendable, Equatable {
    public var suggestedName: String
    public var data: Data

    public init(suggestedName: String, data: Data) {
        self.suggestedName = suggestedName
        self.data = data
    }
}

/// Errors surfaced by immediate message transport attempts.
public enum WatchTransportError: Error, Sendable, Equatable {
    /// The counterpart is not currently reachable for `sendMessage` / `sendMessageData`.
    case notReachable
    /// A reply arrived but could not be decoded into a `WatchTransportEnvelope`.
    case invalidReply
    /// The payload exceeded the fast-path size ceiling and must use `transferFile`.
    case payloadTooLarge
}

/// Outbound transport surface. Each app target implements this over
/// `WCSession`:
/// - `enqueueReliable` → `transferUserInfo` (durable, ordered, background)
/// - `enqueueFile` → `transferFile` with the envelope as metadata
/// - `publishContext` → `updateApplicationContext` (replaceable state)
/// - `sendImmediate` → `sendMessage` (reachable-only low-latency control/acks)
/// - `sendFileImmediate` → `sendMessageData` with `WatchFastFileFrame` for
///   small reachable audio segments (falling back to `enqueueFile` on failure)
///
/// Reachability is an optimization for immediacy only; durability always
/// comes from the reliable channels.
public protocol WatchTransportSink: AnyObject, Sendable {
    func enqueueReliable(_ envelope: WatchTransportEnvelope)
    func enqueueFile(_ file: WatchFilePayload, envelope: WatchTransportEnvelope)
    func publishContext(_ envelope: WatchTransportEnvelope)
    func sendImmediate(_ envelope: WatchTransportEnvelope)
    func sendImmediate(
        _ envelope: WatchTransportEnvelope,
        fallbackToReliable: Bool,
        replyHandler: (@Sendable (Result<WatchTransportEnvelope, Error>) -> Void)?
    )
    func sendFileImmediate(
        _ file: WatchFilePayload,
        envelope: WatchTransportEnvelope,
        replyHandler: (@Sendable (Result<WatchTransportEnvelope, Error>) -> Void)?
    )
}

public extension WatchTransportSink {
    /// Backward-compatible default for transports that do not yet implement
    /// reply-handler messaging.
    func sendImmediate(
        _ envelope: WatchTransportEnvelope,
        fallbackToReliable: Bool,
        replyHandler: (@Sendable (Result<WatchTransportEnvelope, Error>) -> Void)?
    ) {
        sendImmediate(envelope)
    }

    /// Backward-compatible default for transports that do not yet implement
    /// reachable `sendMessageData` fast-path file delivery: delegates directly
    /// to durable `enqueueFile(_:envelope:)` without invoking a duplicate
    /// failure fallback.
    func sendFileImmediate(
        _ file: WatchFilePayload,
        envelope: WatchTransportEnvelope,
        replyHandler: (@Sendable (Result<WatchTransportEnvelope, Error>) -> Void)?
    ) {
        enqueueFile(file, envelope: envelope)
    }
}

/// Inbound transport surface: the connectivity bridge in each app target
/// decodes delegate callbacks and forwards them here.
public protocol WatchTransportReceiver: AnyObject, Sendable {
    func receive(_ envelope: WatchTransportEnvelope)
    func receiveFile(_ file: WatchFilePayload, envelope: WatchTransportEnvelope)
}
