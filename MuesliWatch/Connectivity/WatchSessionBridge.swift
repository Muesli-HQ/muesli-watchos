import Foundation
import WatchConnectivity
import WatchShared

/// Watch-side Watch Connectivity bridge. Maps the channel taxonomy 1:1:
/// - `transferFile` for audio segments (passing the durable
///   `.completeUntilFirstUserAuthentication` store URL directly, never copying
///   into `temporaryDirectory`)
/// - `transferUserInfo` for manifests/receipts/results/re-requests and any
///   unreachable-time fallback
/// - `updateApplicationContext` for replaceable phone-availability state
/// - `sendMessage` (with or without reply handler) only when reachable
///
/// Durability never depends on reachability: anything important rides the
/// reliable channels, and the Watch keeps its audio until the durable
/// import receipt arrives.
final class WatchSessionBridge: NSObject, WatchTransportSink, @unchecked Sendable {
    /// Decoded inbound payloads are forwarded here (the transfer session).
    var receiver: (any WatchTransportReceiver)?

    /// Resolves the durable on-disk segment file URL in `WatchCaptureStore` so
    /// `transferFile` sends the encrypted Application Support file directly.
    var segmentFileURLResolver: (@Sendable (_ captureID: UUID, _ index: Int) -> URL?)?

    /// Fired once `WCSession` finishes activating with the set of segment keys
    /// already queued in `session.outstandingFileTransfers`.
    var onActivated: (@Sendable (_ inFlightTransferKeys: Set<WatchSegmentTransferKey>) -> Void)?

    /// Fired whenever `WCSession` reachability changes (and upon activation).
    var onReachabilityChanged: (@Sendable (_ isReachable: Bool) -> Void)?

    /// Fired when `WCSession` finishes (or fails) an outbound file transfer.
    var onFileTransferFinished: (@Sendable (_ captureID: UUID, _ index: Int, _ error: Error?) -> Void)?

    private var session: WCSession? {
        WCSession.isSupported() ? WCSession.default : nil
    }

    var isActivated: Bool {
        session?.activationState == .activated
    }

    var isReachable: Bool {
        session?.isReachable ?? false
    }

    /// Protected fallback directory used ONLY if a caller enqueues raw file
    /// bytes without an existing durable URL on disk.
    private lazy var fallbackOutboxDirectory: URL = {
        let support = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        let url = support
            .appendingPathComponent("MuesliWatch", isDirectory: true)
            .appendingPathComponent("OutboxFallback", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        )
        return url
    }()

    func activate() {
        cleanupLegacyTemporaryOutbox()
        guard let session else {
            onActivated?([])
            return
        }
        session.delegate = self
        session.activate()
    }

    /// Returns canonical `WatchSegmentTransferKey` entries for every segment
    /// file currently queued inside `WCSession.outstandingFileTransfers`.
    var outstandingSegmentKeys: Set<WatchSegmentTransferKey> {
        guard let session, session.activationState == .activated else { return [] }
        return Self.extractTransferKeys(from: session.outstandingFileTransfers)
    }

    /// Suspends while watchOS drains pending WatchConnectivity callbacks in
    /// `.backgroundTask(.watchConnectivity)` so the system does not re-suspend
    /// the Watch app before receipts/results arrive.
    func waitForPendingContentDrain(timeout: Duration = .seconds(10)) async {
        guard let session else { return }
        if session.activationState == .notActivated {
            session.delegate = self
            session.activate()
        }
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while !Task.isCancelled && clock.now < deadline {
            if session.activationState == .activated && !session.hasContentPending {
                return
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    // MARK: - WatchTransportSink

    func enqueueReliable(_ envelope: WatchTransportEnvelope) {
        session?.transferUserInfo(envelope.asDictionary())
    }

    func enqueueFile(_ file: WatchFilePayload, envelope: WatchTransportEnvelope) {
        guard let session else { return }

        // Prevent duplicate file transfers if WCSession already has this
        // segment queued in `outstandingFileTransfers`.
        if let key = WatchSegmentTransferKey(envelope: envelope),
           session.activationState == .activated,
           Self.extractTransferKeys(from: session.outstandingFileTransfers).contains(key)
        {
            return
        }

        // Prefer the durable `.completeUntilFirstUserAuthentication` file in
        // WatchCaptureStore directly (zero extra disk copy).
        if let key = WatchSegmentTransferKey(envelope: envelope),
           let durableURL = segmentFileURLResolver?(key.captureID, key.index),
           FileManager.default.fileExists(atPath: durableURL.path)
        {
            session.transferFile(durableURL, metadata: envelope.asDictionary())
            return
        }

        // Fallback when raw bytes are supplied without a store file on disk.
        let fallbackURL = fallbackOutboxDirectory.appendingPathComponent(file.suggestedName)
        do {
            try file.data.write(to: fallbackURL, options: .atomic)
            try? FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: fallbackURL.path
            )
            session.transferFile(fallbackURL, metadata: envelope.asDictionary())
        } catch {
            NSLog("[WatchSessionBridge] failed to stage fallback file \(file.suggestedName): \(error)")
        }
    }

    func sendFileImmediate(
        _ file: WatchFilePayload,
        envelope: WatchTransportEnvelope,
        replyHandler: (@Sendable (Result<WatchTransportEnvelope, Error>) -> Void)?
    ) {
        guard file.data.count <= WatchFastFileFrame.maxFastPathSegmentBytes else {
            if let replyHandler {
                replyHandler(.failure(WatchTransportError.payloadTooLarge))
            } else {
                enqueueFile(file, envelope: envelope)
            }
            return
        }

        guard let session, session.activationState == .activated, session.isReachable else {
            if let replyHandler {
                replyHandler(.failure(WatchTransportError.notReachable))
            } else {
                enqueueFile(file, envelope: envelope)
            }
            return
        }

        let frameData: Data
        do {
            frameData = try WatchFastFileFrame.encode(envelope: envelope, fileData: file.data)
        } catch {
            if let replyHandler {
                replyHandler(.failure(error))
            } else {
                enqueueFile(file, envelope: envelope)
            }
            return
        }

        session.sendMessageData(
            frameData,
            replyHandler: { replyData in
                if let replyEnvelope = WatchFastFileFrame.decodeEnvelope(replyData) {
                    replyHandler?(.success(replyEnvelope))
                } else {
                    replyHandler?(.failure(WatchTransportError.invalidReply))
                }
            },
            errorHandler: { [weak self] error in
                if let replyHandler {
                    replyHandler(.failure(error))
                } else {
                    self?.enqueueFile(file, envelope: envelope)
                }
            }
        )
    }

    func publishContext(_ envelope: WatchTransportEnvelope) {
        guard let session, session.activationState == .activated else { return }
        try? session.updateApplicationContext(envelope.asDictionary())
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

    // MARK: - Helpers

    private func cleanupLegacyTemporaryOutbox() {
        let legacyOutbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("MuesliWatchOutbox", isDirectory: true)
        if FileManager.default.fileExists(atPath: legacyOutbox.path) {
            try? FileManager.default.removeItem(at: legacyOutbox)
        }
    }

    private static func extractTransferKeys(
        from transfers: [WCSessionFileTransfer]
    ) -> Set<WatchSegmentTransferKey> {
        var keys: Set<WatchSegmentTransferKey> = []
        for transfer in transfers {
            guard
                let metadata = transfer.file.metadata,
                let key = WatchSegmentTransferKey(metadata: metadata)
            else { continue }
            keys.insert(key)
        }
        return keys
    }
}

extension WatchSessionBridge: WCSessionDelegate {
    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        if let error {
            NSLog("[WatchSessionBridge] activation error: \(error)")
        }
        guard activationState == .activated else { return }

        // Hydrate any cached application context (e.g. phone availability)
        // delivered while the Watch app was suspended or terminated.
        let cachedContext = session.receivedApplicationContext
        if !cachedContext.isEmpty, let envelope = WatchTransportEnvelope(dictionary: cachedContext) {
            receiver?.receive(envelope)
        }

        onReachabilityChanged?(session.isReachable)
        let inFlight = Self.extractTransferKeys(from: session.outstandingFileTransfers)
        onActivated?(inFlight)
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        onReachabilityChanged?(session.isReachable)
    }

    nonisolated func session(
        _ session: WCSession,
        didFinish fileTransfer: WCSessionFileTransfer,
        error: Error?
    ) {
        // Only clean up files written to our fallback directory — never touch
        // durable `WatchCaptureStore` segment files (those are deleted solely
        // upon receiving the iPhone's durable `.importComplete` receipt).
        let fileURL = fileTransfer.file.fileURL
        if fileURL.path.contains("/OutboxFallback/") {
            try? FileManager.default.removeItem(at: fileURL)
        }

        if let error {
            NSLog("[WatchSessionBridge] file transfer failed (\(fileURL.lastPathComponent)): \(error)")
        }

        guard
            let metadata = fileTransfer.file.metadata,
            let key = WatchSegmentTransferKey(metadata: metadata)
        else {
            return
        }
        onFileTransferFinished?(key.captureID, key.index, error)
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
