import Foundation
import WatchConnectivity
import WatchShared

/// Watch-side Watch Connectivity bridge. Maps the channel taxonomy 1:1:
/// - `transferFile` for audio segments (descriptor envelope as metadata)
/// - `transferUserInfo` for manifests/receipts/results/re-requests and any
///   unreachable-time fallback
/// - `updateApplicationContext` for replaceable phone-availability state
/// - `sendMessage` only when reachable, for immediate acknowledgements
///
/// Durability never depends on reachability: anything important rides the
/// reliable channels, and the Watch keeps its audio until the durable
/// import receipt arrives.
final class WatchSessionBridge: NSObject, WatchTransportSink, @unchecked Sendable {
    /// Decoded inbound payloads are forwarded here (the transfer session).
    var receiver: (any WatchTransportReceiver)?

    private var session: WCSession? {
        WCSession.isSupported() ? WCSession.default : nil
    }

    /// Staging directory for file payloads about to be handed to
    /// `transferFile` (which requires on-disk URLs).
    private lazy var outboxDirectory: URL = {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("MuesliWatchOutbox", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true
        )
        return url
    }()

    func activate() {
        guard let session else { return }
        session.delegate = self
        session.activate()
    }

    // MARK: - WatchTransportSink

    func enqueueReliable(_ envelope: WatchTransportEnvelope) {
        session?.transferUserInfo(envelope.asDictionary())
    }

    func enqueueFile(_ file: WatchFilePayload, envelope: WatchTransportEnvelope) {
        guard let session else { return }
        let url = outboxDirectory.appendingPathComponent(file.suggestedName)
        do {
            try file.data.write(to: url, options: .atomic)
        } catch {
            return
        }
        session.transferFile(url, metadata: envelope.asDictionary())
    }

    func publishContext(_ envelope: WatchTransportEnvelope) {
        guard let session else { return }
        try? session.updateApplicationContext(envelope.asDictionary())
    }

    func sendImmediate(_ envelope: WatchTransportEnvelope) {
        guard let session, session.isReachable else {
            // Unreachable: the reliable channel preserves the command.
            enqueueReliable(envelope)
            return
        }
        session.sendMessage(envelope.asDictionary(), replyHandler: nil) { [weak self] _ in
            // Delivery failure: fall back to the durable channel.
            self?.enqueueReliable(envelope)
        }
    }
}

extension WatchSessionBridge: WCSessionDelegate {
    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        // Relaunch reconciliation is driven by the coordinator; nothing to
        // do here beyond keeping the session active.
    }

    nonisolated func session(
        _ session: WCSession,
        didReceiveUserInfo userInfo: [String: Any] = [:]
    ) {
        guard let envelope = WatchTransportEnvelope(dictionary: userInfo) else { return }
        receiver?.receive(envelope)
    }

    nonisolated func session(
        _ session: WCSession,
        didReceiveMessage message: [String: Any]
    ) {
        guard let envelope = WatchTransportEnvelope(dictionary: message) else { return }
        receiver?.receive(envelope)
    }

    nonisolated func session(
        _ session: WCSession,
        didReceiveApplicationContext applicationContext: [String: Any]
    ) {
        guard let envelope = WatchTransportEnvelope(dictionary: applicationContext) else {
            return
        }
        receiver?.receive(envelope)
    }

    nonisolated func session(
        _ session: WCSession,
        didReceive file: WCSessionFile
    ) {
        // The Watch never receives audio files; nothing to stage.
        guard
            let metadata = file.metadata,
            let envelope = WatchTransportEnvelope(dictionary: metadata)
        else {
            return
        }
        receiver?.receive(envelope)
    }
}
