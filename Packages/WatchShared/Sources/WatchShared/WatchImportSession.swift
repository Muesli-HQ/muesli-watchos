import Foundation

/// iPhone-side orchestration: receives manifests and segment files, stages
/// them durably before acknowledging, verifies integrity, dedupes by
/// capture ID + segment index, and drives the import job state machine.
///
/// Storage and transcription scheduling live in the app target behind the
/// injected handlers; this type performs no file I/O itself.
public final class WatchImportSession: WatchTransportReceiver, @unchecked Sendable {
    private static let handledCommandCacheLimit = 128

    private let lock = NSLock()
    private var jobs: [UUID: WatchImportJob]
    private var _remoteCommandHandler: (@Sendable (_ command: WatchRemoteCommand) -> WatchRemoteCommandAck)?
    private var _asyncRemoteCommandHandler: (@Sendable (_ command: WatchRemoteCommand) async -> WatchRemoteCommandAck)?
    private var handledRemoteCommands: [UUID: WatchRemoteCommandAck] = [:]
    private var handledRemoteCommandOrder: [UUID] = []
    private var inFlightRemoteCommandTasks: [UUID: Task<WatchRemoteCommandAck, Never>] = [:]

    private let sink: WatchTransportSink
    /// Must copy the bytes into durable staging before returning. Return
    /// value reports whether staging succeeded.
    private let stageFileHandler: @Sendable (_ captureID: UUID, _ index: Int, _ data: Data) -> Bool
    private let persistHandler: @Sendable (_ jobs: [UUID: WatchImportJob]) -> Void
    private let resultHandler: @Sendable (_ summary: WatchResultSummary) -> Void
    /// Called when a job becomes fully staged and is ready to wait behind
    /// the engine queue.
    private let stagedHandler: @Sendable (_ captureID: UUID) -> Void
    private let now: @Sendable () -> Date

    public init(
        jobs: [UUID: WatchImportJob] = [:],
        sink: WatchTransportSink,
        stageFile: @escaping @Sendable (UUID, Int, Data) -> Bool,
        persist: @escaping @Sendable ([UUID: WatchImportJob]) -> Void,
        onResult: @escaping @Sendable (WatchResultSummary) -> Void,
        onStaged: @escaping @Sendable (UUID) -> Void,
        onRemoteCommand: (@Sendable (WatchRemoteCommand) -> WatchRemoteCommandAck)? = nil,
        onRemoteCommandAsync: (@Sendable (WatchRemoteCommand) async -> WatchRemoteCommandAck)? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.jobs = jobs
        self._remoteCommandHandler = onRemoteCommand
        self._asyncRemoteCommandHandler = onRemoteCommandAsync
        self.sink = sink
        self.stageFileHandler = stageFile
        self.persistHandler = persist
        self.resultHandler = onResult
        self.stagedHandler = onStaged
        self.now = now
    }

    public var snapshot: [UUID: WatchImportJob] {
        withLock { jobs }
    }

    /// Synchronous handler for `WatchRemoteCommand` payloads. Useful for
    /// tests and harness implementations.
    public var remoteCommandHandler: (@Sendable (WatchRemoteCommand) -> WatchRemoteCommandAck)? {
        get { withLock { _remoteCommandHandler } }
        set { withLock { _remoteCommandHandler = newValue } }
    }

    /// Asynchronous handler for `WatchRemoteCommand` payloads (for example
    /// awaiting `@MainActor` recorder startup in the iOS app).
    public var asyncRemoteCommandHandler: (@Sendable (WatchRemoteCommand) async -> WatchRemoteCommandAck)? {
        get { withLock { _asyncRemoteCommandHandler } }
        set { withLock { _asyncRemoteCommandHandler = newValue } }
    }

    // MARK: - WatchTransportReceiver

    public func receive(_ envelope: WatchTransportEnvelope) {
        switch envelope.type {
        case .manifest:
            guard let manifest = try? envelope.decode(WatchCaptureManifest.self) else { return }
            apply(.manifestReceived(manifest), captureID: manifest.captureID)

        case .remoteCommand:
            guard let command = try? envelope.decode(WatchRemoteCommand.self) else { return }
            let hasSync = withLock { _remoteCommandHandler != nil }
            let hasAsync = withLock { _asyncRemoteCommandHandler != nil }
            if !hasSync, hasAsync {
                Task { [weak self] in
                    guard let self else { return }
                    let ack = await self.handleRemoteCommand(command)
                    self.sendRemoteCommandAck(ack)
                }
            } else {
                let ack = handleRemoteCommand(command)
                sendRemoteCommandAck(ack)
            }

        case .segmentDescriptor, .receipt, .remoteCommandAck, .phoneAvailability,
             .statusUpdate, .segmentReRequest, .resultSummary, .historySync:
            // Files arrive via receiveFile; the rest are Watch-owned.
            break
        }
    }

    public func receiveFile(_ file: WatchFilePayload, envelope: WatchTransportEnvelope) {
        guard envelope.type == .segmentDescriptor else { return }
        guard let descriptor = try? envelope.decode(WatchAudioSegmentDescriptor.self) else { return }

        // 1. Durable staging must happen before any acknowledgement. The
        //    Watch keeps its copy until the durable import receipt, so a
        //    staging failure only costs us a retry.
        guard stageFileHandler(descriptor.captureID, descriptor.index, file.data) else {
            let receipt = WatchTransferReceipt(
                subject: .segment(captureID: descriptor.captureID, index: descriptor.index),
                verdict: .rejected,
                reason: .retryLater,
                issuedAt: now()
            )
            send(receipt)
            return
        }

        // 2. Verify byte count + SHA-256 against the descriptor.
        let verification = WatchIntegrity.verify(file.data, descriptor: descriptor)
        apply(
            .segmentStaged(descriptor: descriptor, verification: verification),
            captureID: descriptor.captureID
        )
    }

    /// Synchronous fast-path receiver for `WCSession.sendMessageData(_:replyHandler:)`.
    /// Decodes a `WatchFastFileFrame` (`MWF1`), stages the segment bytes
    /// durably before acknowledging, verifies byte count + SHA-256, advances
    /// `WatchImportReducer`, and returns the resulting `WatchTransferReceipt`
    /// envelope to send directly back via `replyHandler`.
    ///
    /// Returns `nil` only if `data` is not a valid `MWF1` segment frame.
    public func handleIncomingFastFileData(_ data: Data) -> WatchTransportEnvelope? {
        guard
            let frame = WatchFastFileFrame.decode(data),
            frame.envelope.type == .segmentDescriptor,
            let descriptor = try? frame.envelope.decode(WatchAudioSegmentDescriptor.self)
        else {
            return nil
        }

        // 1. Durable staging must happen before any acknowledgement.
        guard stageFileHandler(descriptor.captureID, descriptor.index, frame.fileData) else {
            let receipt = WatchTransferReceipt(
                subject: .segment(captureID: descriptor.captureID, index: descriptor.index),
                verdict: .rejected,
                reason: .retryLater,
                issuedAt: now()
            )
            return try? WatchTransportEnvelope.encode(receipt, type: .receipt)
        }

        // 2. Verify byte count + SHA-256 and advance the reducer.
        let verification = WatchIntegrity.verify(frame.fileData, descriptor: descriptor)
        let effects = applyReturningEffects(
            .segmentStaged(descriptor: descriptor, verification: verification),
            captureID: descriptor.captureID,
            suppressSegmentReceiptTransport: true
        )

        var segmentReceipt: WatchTransferReceipt?
        var importCompleteReceipt: WatchTransferReceipt?
        for effect in effects {
            guard case .sendReceipt(let receipt) = effect else { continue }
            switch receipt.subject {
            case .importComplete:
                importCompleteReceipt = receipt
            case .segment:
                segmentReceipt = receipt
            }
        }

        if let primary = importCompleteReceipt ?? segmentReceipt {
            return try? WatchTransportEnvelope.encode(primary, type: .receipt)
        }

        // Terminal verified jobs ignore late segments in the reducer; reply
        // with an accepted duplicate importComplete receipt so the Watch does
        // not fall back to transferFile on a late fast-path resend.
        let isTerminalVerified: Bool = withLock {
            guard let job = jobs[descriptor.captureID] else { return false }
            return job.state.isTerminal && job.allExpectedSegmentsVerified
        }
        if isTerminalVerified {
            let receipt = WatchTransferReceipt(
                subject: .importComplete(captureID: descriptor.captureID),
                verdict: .accepted,
                reason: .duplicateAccepted,
                issuedAt: now()
            )
            return try? WatchTransportEnvelope.encode(receipt, type: .receipt)
        }
        return nil
    }

    // MARK: - Remote iPhone Mic commands

    /// Processes a remote command synchronously with schema validation and
    /// `commandID` idempotency deduplication. Suitable for synchronous
    /// handlers and `WCSessionDelegate.session(_:didReceiveMessage:replyHandler:)`.
    public func handleRemoteCommand(_ command: WatchRemoteCommand) -> WatchRemoteCommandAck {
        let timestamp = now()
        guard command.schemaVersion <= WatchSchema.current else {
            return WatchRemoteCommandAck(
                commandID: command.commandID,
                captureID: command.captureID,
                action: command.action,
                accepted: false,
                reason: .unsupportedSchema,
                issuedAt: timestamp
            )
        }
        if let cached = lookupCachedRemoteCommandAck(for: command, now: timestamp) {
            return cached
        }
        let handler = withLock { _remoteCommandHandler }
        let ack: WatchRemoteCommandAck
        if let handler {
            ack = handler(command)
        } else {
            ack = WatchRemoteCommandAck(
                commandID: command.commandID,
                captureID: command.captureID,
                action: command.action,
                accepted: false,
                reason: .engineUnavailable,
                issuedAt: timestamp
            )
        }
        recordHandledRemoteCommand(ack)
        return ack
    }

    /// Processes a remote command asynchronously with schema validation and
    /// `commandID` idempotency deduplication (including concurrent in-flight
    /// redeliveries of the same `commandID`).
    public func handleRemoteCommand(_ command: WatchRemoteCommand) async -> WatchRemoteCommandAck {
        let timestamp = now()
        guard command.schemaVersion <= WatchSchema.current else {
            return WatchRemoteCommandAck(
                commandID: command.commandID,
                captureID: command.captureID,
                action: command.action,
                accepted: false,
                reason: .unsupportedSchema,
                issuedAt: timestamp
            )
        }

        enum LookupOutcome {
            case cached(WatchRemoteCommandAck)
            case inFlight(Task<WatchRemoteCommandAck, Never>)
            case startNew(Task<WatchRemoteCommandAck, Never>)
        }

        let outcome: LookupOutcome = withLock {
            if let cached = handledRemoteCommands[command.commandID] {
                return .cached(Self.dedupedAck(from: cached, command: command, now: timestamp))
            }
            if let existingTask = inFlightRemoteCommandTasks[command.commandID] {
                return .inFlight(existingTask)
            }
            let asyncHandler = _asyncRemoteCommandHandler
            let syncHandler = _remoteCommandHandler
            let clock = now
            let task = Task<WatchRemoteCommandAck, Never> {
                if let asyncHandler {
                    return await asyncHandler(command)
                }
                if let syncHandler {
                    return syncHandler(command)
                }
                return WatchRemoteCommandAck(
                    commandID: command.commandID,
                    captureID: command.captureID,
                    action: command.action,
                    accepted: false,
                    reason: .engineUnavailable,
                    issuedAt: clock()
                )
            }
            inFlightRemoteCommandTasks[command.commandID] = task
            return .startNew(task)
        }

        switch outcome {
        case .cached(let ack):
            return ack

        case .inFlight(let task):
            let primaryAck = await task.value
            return Self.dedupedAck(from: primaryAck, command: command, now: now())

        case .startNew(let task):
            let ack = await task.value
            withLock {
                inFlightRemoteCommandTasks.removeValue(forKey: command.commandID)
                recordHandledRemoteCommandLocked(ack)
            }
            return ack
        }
    }

    /// Sends a `WatchRemoteCommandAck` to the Watch over the reliable channel.
    public func sendRemoteCommandAck(_ ack: WatchRemoteCommandAck) {
        guard let envelope = try? WatchTransportEnvelope.encode(ack, type: .remoteCommandAck) else {
            return
        }
        sink.enqueueReliable(envelope)
    }

    // MARK: - Transcription lifecycle (driven by the app's scheduler)

    public func markTranscriptionQueued(captureID: UUID) {
        apply(.transcriptionQueued, captureID: captureID)
    }

    public func markTranscriptionStarted(captureID: UUID) {
        apply(.transcriptionStarted, captureID: captureID)
    }

    public func finishTranscription(_ summary: WatchResultSummary) {
        apply(.transcriptionFinished(summary), captureID: summary.captureID)
    }

    public func retryTranscription(captureID: UUID) {
        apply(.retryTranscription, captureID: captureID)
    }

    public func fail(captureID: UUID, reason: String) {
        apply(.failed(reason: reason), captureID: captureID)
    }

    /// Replaceable readiness state for the Watch's iPhone Mic affordance.
    public func publishAvailability(_ availability: WatchPhoneAvailability) {
        guard let envelope = try? WatchTransportEnvelope.encode(
            availability,
            type: .phoneAvailability
        ) else { return }
        sink.publishContext(envelope)
    }

    /// Pushes up to 20 most recent Watch-originated summaries to the Watch
    /// over the reliable channel so Watch history converges after reinstalls,
    /// remote iPhone captures, or iPhone-side retries.
    public func publishHistorySync(_ summaries: [WatchResultSummary]) {
        let sync = WatchHistorySync(summaries: summaries, updatedAt: now())
        guard let envelope = try? WatchTransportEnvelope.encode(
            sync,
            type: .historySync
        ) else { return }
        sink.enqueueReliable(envelope)
    }

    // MARK: - Internals

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private func lookupCachedRemoteCommandAck(
        for command: WatchRemoteCommand,
        now: Date
    ) -> WatchRemoteCommandAck? {
        withLock {
            guard let cached = handledRemoteCommands[command.commandID] else { return nil }
            return Self.dedupedAck(from: cached, command: command, now: now)
        }
    }

    private static func dedupedAck(
        from cached: WatchRemoteCommandAck,
        command: WatchRemoteCommand,
        now: Date
    ) -> WatchRemoteCommandAck {
        guard cached.accepted else { return cached }
        return WatchRemoteCommandAck(
            schemaVersion: cached.schemaVersion,
            commandID: command.commandID,
            captureID: command.captureID,
            action: command.action,
            accepted: true,
            reason: .duplicateAccepted,
            availability: cached.availability,
            issuedAt: now
        )
    }

    private func recordHandledRemoteCommand(_ ack: WatchRemoteCommandAck) {
        withLock {
            recordHandledRemoteCommandLocked(ack)
        }
    }

    private func recordHandledRemoteCommandLocked(_ ack: WatchRemoteCommandAck) {
        if handledRemoteCommands[ack.commandID] == nil {
            handledRemoteCommandOrder.append(ack.commandID)
        }
        handledRemoteCommands[ack.commandID] = ack
        while handledRemoteCommandOrder.count > Self.handledCommandCacheLimit {
            let evicted = handledRemoteCommandOrder.removeFirst()
            handledRemoteCommands.removeValue(forKey: evicted)
        }
    }

    private func apply(_ event: WatchImportEvent, captureID: UUID) {
        _ = applyReturningEffects(
            event,
            captureID: captureID,
            suppressSegmentReceiptTransport: false
        )
    }

    private func applyReturningEffects(
        _ event: WatchImportEvent,
        captureID: UUID,
        suppressSegmentReceiptTransport: Bool
    ) -> [WatchImportEffect] {
        let (wasStaged, isStaged, wasTerminal, effects): (Bool, Bool, Bool, [WatchImportEffect]) = withLock {
            var job = jobs[captureID] ?? WatchImportJob(captureID: captureID, now: now())
            let wasStaged = job.state == .staged
            let wasTerminal = job.state.isTerminal
            let effects = WatchImportReducer.reduce(&job, event, now: now())
            let isStaged = job.state == .staged
            jobs[captureID] = job
            return (wasStaged, isStaged, wasTerminal, effects)
        }

        perform(
            effects,
            notifyLocalResult: !wasTerminal,
            suppressSegmentReceiptTransport: suppressSegmentReceiptTransport
        )
        if !wasStaged, isStaged {
            stagedHandler(captureID)
        }
        return effects
    }

    private func perform(
        _ effects: [WatchImportEffect],
        notifyLocalResult: Bool,
        suppressSegmentReceiptTransport: Bool
    ) {
        var didPersist = false
        for effect in effects {
            switch effect {
            case .persist:
                guard !didPersist else { continue }
                didPersist = true
                persistHandler(snapshot)

            case .sendReceipt(let receipt):
                if suppressSegmentReceiptTransport, case .segment = receipt.subject {
                    continue
                }
                send(receipt)

            case .sendStatus(let update):
                guard let envelope = try? WatchTransportEnvelope.encode(
                    update,
                    type: .statusUpdate
                ) else { continue }
                sink.enqueueReliable(envelope)

            case .sendSegmentReRequest(let request):
                guard let envelope = try? WatchTransportEnvelope.encode(
                    request,
                    type: .segmentReRequest
                ) else { continue }
                sink.enqueueReliable(envelope)

            case .publishResult(let summary):
                guard let envelope = try? WatchTransportEnvelope.encode(
                    summary,
                    type: .resultSummary
                ) else { continue }
                sink.enqueueReliable(envelope)
                if notifyLocalResult {
                    resultHandler(summary)
                }
            }
        }
    }

    private func send(_ receipt: WatchTransferReceipt) {
        guard let envelope = try? WatchTransportEnvelope.encode(receipt, type: .receipt) else {
            return
        }
        sink.enqueueReliable(envelope)
    }
}
