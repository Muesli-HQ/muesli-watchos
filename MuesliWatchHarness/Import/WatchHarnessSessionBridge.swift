import Foundation
import WatchConnectivity
import WatchShared

/// iPhone-side Watch Connectivity bridge for the companion harness. Same
/// channel taxonomy as the Watch side; additionally copies incoming
/// temporary files into memory before the delegate returns so the import
/// session can stage them durably before any acknowledgement, and supports
/// interactive `sendMessage` replies for remote iPhone Mic commands.
final class WatchHarnessSessionBridge: NSObject, WatchTransportSink, @unchecked Sendable {
    var receiver: (any WatchTransportReceiver)?

    /// Fired when activation, pairing/watch-install state, or reachability changes.
    var onWatchStateChanged: (@Sendable (_ isPaired: Bool, _ isWatchAppInstalled: Bool, _ isReachable: Bool) -> Void)?

    /// Handles interactive messages that expect a reply envelope (e.g.,
    /// `WatchRemoteCommand` → `WatchRemoteCommandAck`).
    var onMessageWithReply: (
        @Sendable (
            _ envelope: WatchTransportEnvelope,
            _ reply: @escaping @Sendable (WatchTransportEnvelope?) -> Void
        ) -> Void
    )?

    /// Handles binary fast-path file frames (`WatchFastFileFrame`) delivered
    /// via `WCSession.sendMessageData` and returns the encoded receipt reply.
    var onMessageDataWithReply: (
        @Sendable (
            _ data: Data,
            _ reply: @escaping @Sendable (Data) -> Void
        ) -> Void
    )?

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
        guard let session, session.activationState == .activated else { return }
        do {
            try session.updateApplicationContext(envelope.asDictionary())
        } catch {
            NSLog("[WatchHarnessSessionBridge] updateApplicationContext failed: \(error)")
        }
    }

    func sendImmediate(_ envelope: WatchTransportEnvelope) {
        sendImmediate(envelope, fallbackToReliable: true, replyHandler: nil)
    }

    func sendImmediate(
        _ envelope: WatchTransportEnvelope,
        fallbackToReliable: Bool,
        replyHandler: (@Sendable (Result<WatchTransportEnvelope, Error>) -> Void)?
    ) {
        guard let session, session.activationState == .activated, session.isReachable else {
            if fallbackToReliable {
                enqueueReliable(envelope)
            }
            replyHandler?(.failure(WatchTransportError.notReachable))
            return
        }

        if let replyHandler {
            session.sendMessage(
                envelope.asDictionary(),
                replyHandler: { reply in
                    if let replyEnvelope = WatchTransportEnvelope(dictionary: reply) {
                        replyHandler(.success(replyEnvelope))
                    } else {
                        replyHandler(.failure(WatchTransportError.invalidReply))
                    }
                },
                errorHandler: { [weak self] error in
                    if fallbackToReliable {
                        self?.enqueueReliable(envelope)
                    }
                    replyHandler(.failure(error))
                }
            )
        } else {
            session.sendMessage(envelope.asDictionary(), replyHandler: nil) { [weak self] _ in
                if fallbackToReliable {
                    self?.enqueueReliable(envelope)
                }
            }
        }
    }

    private func reportWatchState(_ session: WCSession) {
        let paired = session.isPaired
        let installed = session.isWatchAppInstalled
        let reachable = session.isReachable
        NSLog(
            "[WatchHarnessSessionBridge] watchState paired=\(paired) appInstalled=\(installed) reachable=\(reachable)"
        )
        onWatchStateChanged?(paired, installed, reachable)
    }
}

extension WatchHarnessSessionBridge: WCSessionDelegate {
    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        if let error {
            NSLog("[WatchHarnessSessionBridge] activation error: \(error)")
        }
        guard activationState == .activated else { return }
        reportWatchState(session)
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }

    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        reportWatchState(session)
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        reportWatchState(session)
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
        didReceiveMessage message: [String: Any],
        replyHandler: @escaping ([String: Any]) -> Void
    ) {
        guard let envelope = WatchTransportEnvelope(dictionary: message) else {
            replyHandler([:])
            return
        }
        if let onMessageWithReply {
            let replyBox = UncheckedReplyHandler(replyHandler)
            onMessageWithReply(envelope) { replyEnvelope in
                replyBox.call(replyEnvelope?.asDictionary() ?? [:])
            }
        } else {
            receiver?.receive(envelope)
            replyHandler([:])
        }
    }

    nonisolated func session(
        _ session: WCSession,
        didReceiveMessageData messageData: Data
    ) {
        onMessageDataWithReply?(messageData) { _ in }
    }

    nonisolated func session(
        _ session: WCSession,
        didReceiveMessageData messageData: Data,
        replyHandler: @escaping (Data) -> Void
    ) {
        if let onMessageDataWithReply {
            let replyBox = UncheckedDataReplyHandler(replyHandler)
            onMessageDataWithReply(messageData) { replyData in
                replyBox.call(replyData)
            }
        } else {
            replyHandler(Data())
        }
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

private struct UncheckedReplyHandler: @unchecked Sendable {
    private let handler: ([String: Any]) -> Void

    init(_ handler: @escaping ([String: Any]) -> Void) {
        self.handler = handler
    }

    func call(_ reply: [String: Any]) {
        handler(reply)
    }
}

private struct UncheckedDataReplyHandler: @unchecked Sendable {
    private let handler: (Data) -> Void

    init(_ handler: @escaping (Data) -> Void) {
        self.handler = handler
    }

    func call(_ data: Data) {
        handler(data)
    }
}
