import Foundation

/// iPhone-side orchestration: receives manifests and segment files, stages
/// them durably before acknowledging, verifies integrity, dedupes by
/// capture ID + segment index, and drives the import job state machine.
///
/// Storage and transcription scheduling live in the app target behind the
/// injected handlers; this type performs no file I/O itself.
public final class WatchImportSession: WatchTransportReceiver, @unchecked Sendable {
    private let lock = NSLock()
    private var jobs: [UUID: WatchImportJob]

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
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.jobs = jobs
        self.sink = sink
        self.stageFileHandler = stageFile
        self.persistHandler = persist
        self.resultHandler = onResult
        self.stagedHandler = onStaged
        self.now = now
    }

    public var snapshot: [UUID: WatchImportJob] {
        lock.lock()
        defer { lock.unlock() }
        return jobs
    }

    // MARK: - WatchTransportReceiver

    public func receive(_ envelope: WatchTransportEnvelope) {
        switch envelope.type {
        case .manifest:
            guard let manifest = try? envelope.decode(WatchCaptureManifest.self) else { return }
            apply(.manifestReceived(manifest), captureID: manifest.captureID)

        case .remoteCommand:
            // Contracts-only in this draft: iPhone Mic control arrives in a
            // later phase. Unknown commands are deliberately not started.
            break

        case .segmentDescriptor, .receipt, .phoneAvailability, .statusUpdate,
             .segmentReRequest, .resultSummary:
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

    // MARK: - Internals

    private func apply(_ event: WatchImportEvent, captureID: UUID) {
        lock.lock()
        var job = jobs[captureID] ?? WatchImportJob(captureID: captureID, now: now())
        let wasStaged = job.state == .staged
        let effects = WatchImportReducer.reduce(&job, event, now: now())
        let isStaged = job.state == .staged
        jobs[captureID] = job
        lock.unlock()

        perform(effects)
        if !wasStaged, isStaged {
            stagedHandler(captureID)
        }
    }

    private func perform(_ effects: [WatchImportEffect]) {
        var didPersist = false
        for effect in effects {
            switch effect {
            case .persist:
                guard !didPersist else { continue }
                didPersist = true
                persistHandler(snapshot)

            case .sendReceipt(let receipt):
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
                resultHandler(summary)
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
