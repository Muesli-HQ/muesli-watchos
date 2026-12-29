import Foundation
import WatchConnectivity
import WatchShared

/// iPhone-side Watch Connectivity bridge for the companion harness. Same
/// channel taxonomy as the Watch side; additionally copies incoming
/// temporary files into memory before the delegate returns so the import
/// session can stage them durably before any acknowledgement.
final class WatchHarnessSessionBridge: NSObject, WatchTransportSink, @unchecked Sendable {
    var receiver: (any WatchTransportReceiver)?
    /// Fired when reachability changes so the coordinator can republish
    /// the phone-availability context.
    var onReachabilityChanged: (@Sendable (Bool) -> Void)?

    private var session: WCSession? {
        WCSession.isSupported() ? WCSession.default : nil
    }

    var isReachable: Bool {
        session?.isReachable ?? false
    }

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
        // The phone never sends audio files to the Watch.
    }

    func publishContext(_ envelope: WatchTransportEnvelope) {
        guard let session else { return }
        try? session.updateApplicationContext(envelope.asDictionary())
    }

    func sendImmediate(_ envelope: WatchTransportEnvelope) {
        guard let session, session.isReachable else {
            enqueueReliable(envelope)
            return
        }
        session.sendMessage(envelope.asDictionary(), replyHandler: nil) { [weak self] _ in
            self?.enqueueReliable(envelope)
        }
    }
}

extension WatchHarnessSessionBridge: WCSessionDelegate {
    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        onReachabilityChanged?(session.isReachable)
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        onReachabilityChanged?(session.isReachable)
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
        didReceive file: WCSessionFile
    ) {
        guard
            let metadata = file.metadata,
            let envelope = WatchTransportEnvelope(dictionary: metadata)
        else {
            return
        }
        // Copy the incoming temporary file BEFORE returning — the system
        // may delete it once this delegate method exits. Durable staging
        // itself happens inside the import session's stage-file handler,
        // synchronously, before any receipt is emitted.
        guard let data = try? Data(contentsOf: file.fileURL) else { return }
        let name = file.fileURL.lastPathComponent
        receiver?.receiveFile(
            WatchFilePayload(suggestedName: name, data: data),
            envelope: envelope
        )
    }
}
