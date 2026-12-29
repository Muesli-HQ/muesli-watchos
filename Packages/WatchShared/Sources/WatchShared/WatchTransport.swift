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

/// Outbound transport surface. Each app target implements this over
/// `WCSession`:
/// - `enqueueReliable` → `transferUserInfo` (durable, ordered, background)
/// - `enqueueFile` → `transferFile` with the envelope as metadata
/// - `publishContext` → `updateApplicationContext` (replaceable state)
/// - `sendImmediate` → `sendMessage` (reachable-only acknowledgements)
///
/// Reachability is an optimization for immediacy only; durability always
/// comes from the reliable channels.
public protocol WatchTransportSink: AnyObject, Sendable {
    func enqueueReliable(_ envelope: WatchTransportEnvelope)
    func enqueueFile(_ file: WatchFilePayload, envelope: WatchTransportEnvelope)
    func publishContext(_ envelope: WatchTransportEnvelope)
    func sendImmediate(_ envelope: WatchTransportEnvelope)
}

/// Inbound transport surface: the connectivity bridge in each app target
/// decodes delegate callbacks and forwards them here.
public protocol WatchTransportReceiver: AnyObject, Sendable {
    func receive(_ envelope: WatchTransportEnvelope)
    func receiveFile(_ file: WatchFilePayload, envelope: WatchTransportEnvelope)
}
