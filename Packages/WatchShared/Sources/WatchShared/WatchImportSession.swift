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
    /// Serializes job state transitions + persistence so concurrent updates
    /// never persist stale snapshots out of order, while keeping `lock`
    /// unheld during persistence callbacks so callers can read `snapshot`
    /// without deadlocking.
    private let mutationLock = NSLock()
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
    private let persistJobHandler: (@Sendable (_ job: WatchImportJob) -> Bool)?
    private let resultHandler: @Sendable (_ summary: WatchResultSummary) -> Void
    /// Called when a job becomes fully staged and is ready to wait behind
    /// the engine queue.
    private let stagedHandler: @Sendable (_ captureID: UUID) -> Void
    private let now: @Sendable () -> Date

    public init(
        jobs: [UUID: WatchImportJob] = [:],
        sink: WatchTransportSink,
        stageFile: @escaping @Sendable (UUID, Int, Data) -> Bool,
        persist: @escaping @Sendable ([UUID: WatchImportJob]) -> Void = { _ in },
        persistJob: (@Sendable (WatchImportJob) -> Bool)? = nil,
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
        self.persistJobHandler = persistJob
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

        // 1. Verify byte count + SHA-256 BEFORE staging so a corrupt duplicate
        //    can never overwrite an already-verified file on disk.
        let verification = WatchIntegrity.verify(file.data, descriptor: descriptor)
        guard verification == .verified else {
            let receipt = WatchTransferReceipt(
                subject: .segment(captureID: descriptor.captureID, index: descriptor.index),
                verdict: .rejected,
                reason: verification,
                issuedAt: now()
            )
            send(receipt)
            return
        }

        // 2. Inspect existing job state before touching disk so late deliveries
        //    never recreate deleted staging directories for terminal jobs or
        //    overwrite already-verified segments.
        switch inspectSegmentPrecondition(captureID: descriptor.captureID, index: descriptor.index) {
        case .terminal:
            return
        case .alreadyVerified:
            let receipt = WatchTransferReceipt(
                subject: .segment(captureID: descriptor.captureID, index: descriptor.index),
                verdict: .accepted,
                reason: .duplicateAccepted,
                issuedAt: now()
            )
            send(receipt)
            return
        case .readyToStage:
            break
        }

        // 3. Durable staging must happen before any acknowledgement. The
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

        apply(
            .segmentStaged(descriptor: descriptor, verification: .verified),
            captureID: descriptor.captureID
        )
    }

    /// Synchronous fast-path receiver for `WCSession.sendMessageData(_:replyHandler:)`.
    /// Decodes a `WatchFastFileFrame` (`MWF1`), verifies byte count + SHA-256
    /// before staging, skips staging for terminal jobs or already-verified
    /// duplicates, stages fresh verified segments durably before acknowledging,
    /// advances `WatchImportReducer`, and returns the resulting
    /// `WatchTransferReceipt` envelope to send directly back via `replyHandler`.
    ///
    /// Returns `nil` if `data` is not a valid `MWF1` segment frame or if a
    /// non-verified terminal job has no receipt to emit.
    public func handleIncomingFastFileData(_ data: Data) -> WatchTransportEnvelope? {
        guard
            let frame = WatchFastFileFrame.decode(data),
            frame.envelope.type == .segmentDescriptor,
            let descriptor = try? frame.envelope.decode(WatchAudioSegmentDescriptor.self)
        else {
            return nil
        }

        // 1. Verify byte count + SHA-256 BEFORE staging so a corrupt duplicate
        //    can never overwrite an already-verified file on disk.
        let verification = WatchIntegrity.verify(frame.fileData, descriptor: descriptor)
        guard verification == .verified else {
            let receipt = WatchTransferReceipt(
                subject: .segment(captureID: descriptor.captureID, index: descriptor.index),
                verdict: .rejected,
                reason: verification,
                issuedAt: now()
            )
            return try? WatchTransportEnvelope.encode(receipt, type: .receipt)
        }

        // 2. Inspect existing job state before touching disk so late deliveries
        //    never recreate deleted staging directories for terminal jobs or
        //    overwrite already-verified segments.
        switch inspectSegmentPrecondition(captureID: descriptor.captureID, index: descriptor.index) {
        case .terminal(let canAcknowledgeImportComplete):
            guard canAcknowledgeImportComplete else { return nil }
            let receipt = WatchTransferReceipt(
                subject: .importComplete(captureID: descriptor.captureID),
                verdict: .accepted,
                reason: .duplicateAccepted,
                issuedAt: now()
            )
            return try? WatchTransportEnvelope.encode(receipt, type: .receipt)

        case .alreadyVerified:
            let receipt = WatchTransferReceipt(
                subject: .segment(captureID: descriptor.captureID, index: descriptor.index),
                verdict: .accepted,
                reason: .duplicateAccepted,
                issuedAt: now()
            )
            return try? WatchTransportEnvelope.encode(receipt, type: .receipt)

        case .readyToStage:
            break
        }

        // 3. Durable staging must happen before any acknowledgement.
        guard stageFileHandler(descriptor.captureID, descriptor.index, frame.fileData) else {
            let receipt = WatchTransferReceipt(
                subject: .segment(captureID: descriptor.captureID, index: descriptor.index),
                verdict: .rejected,
                reason: .retryLater,
                issuedAt: now()
            )
            return try? WatchTransportEnvelope.encode(receipt, type: .receipt)
        }

        // 4. Advance the reducer and persist durably before acknowledging.
        let effects = applyReturningEffects(
            .segmentStaged(descriptor: descriptor, verification: .verified),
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

        // Fallback if a concurrent transition made the job terminal while
        // staging was in flight.
        let isTerminalAckable: Bool = withLock {
            guard let job = jobs[descriptor.captureID] else { return false }
            return job.state == .completed || (job.state.isTerminal && job.allExpectedSegmentsVerified)
        }
        if isTerminalAckable {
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

    @discardableResult
    public func markTranscriptionQueued(captureID: UUID) -> Bool {
        apply(.transcriptionQueued, captureID: captureID)
    }

    @discardableResult
    public func markTranscriptionStarted(captureID: UUID) -> Bool {
        apply(.transcriptionStarted, captureID: captureID)
    }

    @discardableResult
    public func finishTranscription(_ summary: WatchResultSummary) -> Bool {
        apply(.transcriptionFinished(summary), captureID: summary.captureID)
    }

    @discardableResult
    public func retryTranscription(captureID: UUID) -> Bool {
        apply(.retryTranscription, captureID: captureID)
    }

    @discardableResult
    public func fail(captureID: UUID, reason: String) -> Bool {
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

    private enum SegmentPrecondition {
        case readyToStage
        case alreadyVerified
        case terminal(canAcknowledgeImportComplete: Bool)
    }

    private func inspectSegmentPrecondition(
        captureID: UUID,
        index: Int
    ) -> SegmentPrecondition {
        withLock {
            guard let job = jobs[captureID] else { return .readyToStage }
            if job.state.isTerminal {
                return .terminal(
                    canAcknowledgeImportComplete: job.state == .completed || job.allExpectedSegmentsVerified
                )
            }
            if job.verifiedSegments[index] != nil {
                return .alreadyVerified
            }
            return .readyToStage
        }
    }

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private func withMutationLock<T>(_ body: () -> T) -> T {
        mutationLock.lock()
        defer { mutationLock.unlock() }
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

    @discardableResult
    private func apply(_ event: WatchImportEvent, captureID: UUID) -> Bool {
        applyReturningOutcome(
            event,
            captureID: captureID,
            suppressSegmentReceiptTransport: false
        ).persisted
    }

    private func applyReturningEffects(
        _ event: WatchImportEvent,
        captureID: UUID,
        suppressSegmentReceiptTransport: Bool
    ) -> [WatchImportEffect] {
        applyReturningOutcome(
            event,
            captureID: captureID,
            suppressSegmentReceiptTransport: suppressSegmentReceiptTransport
        ).effects
    }

    private func applyReturningOutcome(
        _ event: WatchImportEvent,
        captureID: UUID,
        suppressSegmentReceiptTransport: Bool
    ) -> (persisted: Bool, effects: [WatchImportEffect]) {
        enum TransitionOutcome {
            case committed(wasStaged: Bool, isStaged: Bool, wasTerminal: Bool, effects: [WatchImportEffect])
            case persistFailed(fallbackEffects: [WatchImportEffect])
        }

        let outcome: TransitionOutcome = withMutationLock {
            let timestamp = now()
            let existing: WatchImportJob = withLock {
                jobs[captureID] ?? WatchImportJob(captureID: captureID, now: timestamp)
            }
            var candidate = existing
            let wasStaged = candidate.state == .staged
            let wasTerminal = candidate.state.isTerminal
            let effects = WatchImportReducer.reduce(&candidate, event, now: timestamp)
            let isStaged = candidate.state == .staged
            let needsPersist = effects.contains(.persist)

            if needsPersist {
                if let persistJobHandler {
                    guard persistJobHandler(candidate) else {
                        return .persistFailed(
                            fallbackEffects: persistenceFailureEffects(for: event, now: timestamp)
                        )
                    }
                    withLock {
                        jobs[captureID] = candidate
                    }
                } else {
                    let fullSnapshot: [UUID: WatchImportJob] = withLock {
                        jobs[captureID] = candidate
                        return jobs
                    }
                    persistHandler(fullSnapshot)
                }
            }

            return .committed(
                wasStaged: wasStaged,
                isStaged: isStaged,
                wasTerminal: wasTerminal,
                effects: effects
            )
        }

        switch outcome {
        case .persistFailed(let fallbackEffects):
            perform(
                fallbackEffects,
                notifyLocalResult: false,
                suppressSegmentReceiptTransport: suppressSegmentReceiptTransport
            )
            return (persisted: false, effects: fallbackEffects)

        case .committed(let wasStaged, let isStaged, let wasTerminal, let effects):
            perform(
                effects,
                notifyLocalResult: !wasTerminal,
                suppressSegmentReceiptTransport: suppressSegmentReceiptTransport
            )
            if !wasStaged, isStaged {
                stagedHandler(captureID)
            }
            return (persisted: true, effects: effects)
        }
    }

    private func persistenceFailureEffects(
        for event: WatchImportEvent,
        now: Date
    ) -> [WatchImportEffect] {
        switch event {
        case .segmentStaged(let descriptor, .verified):
            return [.sendReceipt(WatchTransferReceipt(
                subject: .segment(captureID: descriptor.captureID, index: descriptor.index),
                verdict: .rejected,
                reason: .retryLater,
                issuedAt: now
            ))]

        case .manifestReceived(let manifest):
            return [.sendReceipt(WatchTransferReceipt(
                subject: .importComplete(captureID: manifest.captureID),
                verdict: .rejected,
                reason: .retryLater,
                issuedAt: now
            ))]

        case .segmentStaged, .transcriptionQueued, .transcriptionStarted,
             .transcriptionFinished, .retryTranscription, .failed:
            return []
        }
    }

    private func perform(
        _ effects: [WatchImportEffect],
        notifyLocalResult: Bool,
        suppressSegmentReceiptTransport: Bool
    ) {
        for effect in effects {
            switch effect {
            case .persist:
                // Persistence already ran atomically before committing job state.
                continue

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
