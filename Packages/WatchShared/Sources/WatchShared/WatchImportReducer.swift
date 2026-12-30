import Foundation

/// iPhone-side import lifecycle for one Watch-originated capture:
/// `receiving → staged → queued → transcribing → completed/failed`.
///
/// `staged` means every expected segment is durably copied and
/// integrity-verified; only then does the phone emit the durable import
/// receipt that lets the Watch delete its audio.
public enum WatchImportState: String, Codable, Sendable, Equatable, CaseIterable {
    case receiving
    case staged
    case queued
    case transcribing
    case completed
    case failed

    public var isTerminal: Bool {
        self == .completed || self == .failed
    }
}

/// Durable iPhone-side job. Keyed by capture ID and segment index so
/// duplicate deliveries dedupe. Later phases will persist these as the
/// `watch_import_jobs` / `watch_import_segments` SQLite tables in muesli-ios.
public struct WatchImportJob: Codable, Sendable, Equatable, Identifiable {
    public var captureID: UUID
    public var manifest: WatchCaptureManifest?
    public var state: WatchImportState
    /// index → verified descriptor. Presence implies durable staging.
    public var verifiedSegments: [Int: WatchAudioSegmentDescriptor]
    public var expectedSegmentCount: Int?
    public var result: WatchResultSummary?
    public var failureReason: String?
    public var updatedAt: Date

    public var id: UUID { captureID }

    public init(captureID: UUID, now: Date = Date()) {
        self.captureID = captureID
        self.manifest = nil
        self.state = .receiving
        self.verifiedSegments = [:]
        self.expectedSegmentCount = nil
        self.result = nil
        self.failureReason = nil
        self.updatedAt = now
    }

    /// Whether the final manifest declares a valid text-only Watch capture
    /// (zero audio segments expected + non-empty `onWatchTranscript`).
    public var isTextOnlyOnWatchCapture: Bool {
        manifest?.isTextOnlyOnWatchCapture ?? false
    }

    /// Expected segment indices minus verified ones. Only meaningful once
    /// the final manifest has declared a positive expected count.
    public var missingSegmentIndices: [Int] {
        guard let expectedSegmentCount, expectedSegmentCount > 0 else { return [] }
        return (0..<expectedSegmentCount).filter { verifiedSegments[$0] == nil }
    }

    public var allExpectedSegmentsVerified: Bool {
        if isTextOnlyOnWatchCapture {
            return true
        }
        guard let expectedSegmentCount, expectedSegmentCount > 0 else { return false }
        return missingSegmentIndices.isEmpty
    }
}

public enum WatchImportEvent: Sendable, Equatable {
    /// A manifest arrived (interim or final). Final manifests pin the
    /// expected segment count.
    case manifestReceived(WatchCaptureManifest)
    /// A segment file was staged. `verification` records the integrity
    /// outcome; only `.verified` and `.duplicateAccepted` segments enter
    /// the verified set.
    case segmentStaged(
        descriptor: WatchAudioSegmentDescriptor,
        verification: WatchTransferReceipt.Reason
    )
    /// The scheduler admitted the job for transcription (engine free).
    case transcriptionQueued
    /// Transcription actually started.
    case transcriptionStarted
    /// Transcription produced a terminal result.
    case transcriptionFinished(WatchResultSummary)
    /// Re-queues a failed job whose segments are still durably staged so
    /// iPhone transcription can be retried cleanly.
    case retryTranscription
    /// Job-level failure (bad payload, storage error, engine failure).
    case failed(reason: String)
}

public enum WatchImportEffect: Sendable, Equatable {
    case persist
    case sendReceipt(WatchTransferReceipt)
    case sendStatus(WatchCaptureStatusUpdate)
    /// Ask the Watch to (re)send the listed missing segments.
    case sendSegmentReRequest(WatchSegmentReRequest)
    /// Terminal result ready to push to the Watch and into local history.
    case publishResult(WatchResultSummary)
}

public enum WatchImportReducer {
    public static func reduce(
        _ job: inout WatchImportJob,
        _ event: WatchImportEvent,
        now: Date = Date()
    ) -> [WatchImportEffect] {
        switch event {
        case .manifestReceived(let manifest):
            guard manifest.captureID == job.captureID else { return [] }
            guard manifest.schemaVersion <= WatchSchema.current else {
                return [.sendReceipt(WatchTransferReceipt(
                    subject: .importComplete(captureID: job.captureID),
                    verdict: .rejected,
                    reason: .unsupportedSchema,
                    issuedAt: now
                ))]
            }
            // Terminal jobs stay immutable; however, if the Watch lost its
            // import receipt or terminal summary and re-announces the final
            // manifest for an already-verified job, re-emit the durable
            // import receipt (and cached terminal result) so the Watch can
            // delete local audio and converge instead of looping forever.
            if job.state.isTerminal {
                guard manifest.isFinal, job.allExpectedSegmentsVerified else { return [] }
                var effects: [WatchImportEffect] = [
                    .sendReceipt(WatchTransferReceipt(
                        subject: .importComplete(captureID: job.captureID),
                        verdict: .accepted,
                        reason: .duplicateAccepted,
                        issuedAt: now
                    ))
                ]
                if let summary = job.result {
                    effects.append(.publishResult(summary))
                }
                return effects
            }

            // Jobs already queued or transcribing keep their current state,
            // but re-emit the durable import receipt and progress status if
            // the Watch re-announces the final manifest after a lost receipt.
            if job.state == .queued || job.state == .transcribing {
                guard manifest.isFinal, job.allExpectedSegmentsVerified else { return [] }
                let phase: WatchCaptureStatusUpdate.RemotePhase =
                    job.state == .transcribing ? .transcribing : .imported
                return [
                    .sendReceipt(WatchTransferReceipt(
                        subject: .importComplete(captureID: job.captureID),
                        verdict: .accepted,
                        reason: .duplicateAccepted,
                        issuedAt: now
                    )),
                    .sendStatus(WatchCaptureStatusUpdate(
                        captureID: job.captureID,
                        phase: phase,
                        updatedAt: now
                    ))
                ]
            }

            job.manifest = manifest
            if manifest.isFinal, let expected = manifest.expectedFinalSegmentCount {
                job.expectedSegmentCount = expected
            }
            job.updatedAt = now
            var effects: [WatchImportEffect] = [.persist]
            // Repair re-requests are evaluated only when a manifest lands;
            // per-segment evaluation would spam re-requests for segments
            // that are merely still in flight on the file channel.
            effects.append(contentsOf: tryCompleteStaging(&job, allowRepair: true, now: now))
            return effects

        case .segmentStaged(let descriptor, let verification):
            guard descriptor.captureID == job.captureID else { return [] }
            guard !job.state.isTerminal else { return [] }
            let subject = WatchTransferReceipt.Subject.segment(
                captureID: job.captureID,
                index: descriptor.index
            )

            switch verification {
            case .verified:
                // Idempotent: an index already staged dedupes — the existing
                // verified copy stands and the duplicate is acknowledged
                // without reimport.
                if job.verifiedSegments[descriptor.index] != nil {
                    return [.sendReceipt(WatchTransferReceipt(
                        subject: subject,
                        verdict: .accepted,
                        reason: .duplicateAccepted,
                        issuedAt: now
                    ))]
                }
                job.verifiedSegments[descriptor.index] = descriptor
                job.updatedAt = now
                var effects: [WatchImportEffect] = [
                    .persist,
                    .sendReceipt(WatchTransferReceipt(
                        subject: subject,
                        verdict: .accepted,
                        reason: .verified,
                        issuedAt: now
                    ))
                ]
                effects.append(contentsOf: tryCompleteStaging(&job, allowRepair: false, now: now))
                return effects

            case .duplicateAccepted:
                return [.sendReceipt(WatchTransferReceipt(
                    subject: subject,
                    verdict: .accepted,
                    reason: .duplicateAccepted,
                    issuedAt: now
                ))]

            case .integrityMismatch, .retryLater, .captureUnknown, .unsupportedSchema:
                return [.sendReceipt(WatchTransferReceipt(
                    subject: subject,
                    verdict: .rejected,
                    reason: verification,
                    issuedAt: now
                ))]
            }

        case .transcriptionQueued:
            guard job.state == .staged || job.state == .receiving else { return [] }
            job.state = .queued
            job.updatedAt = now
            return [.persist]

        case .transcriptionStarted:
            guard job.state == .queued || job.state == .staged else { return [] }
            job.state = .transcribing
            job.updatedAt = now
            return [
                .persist,
                .sendStatus(WatchCaptureStatusUpdate(
                    captureID: job.captureID,
                    phase: .transcribing,
                    updatedAt: now
                ))
            ]

        case .transcriptionFinished(let summary):
            guard summary.captureID == job.captureID else { return [] }
            guard !job.state.isTerminal else { return [] }
            job.result = summary
            job.state = summary.terminalState == .completed ? .completed : .failed
            job.failureReason = summary.failureReason
            job.updatedAt = now
            return [.persist, .publishResult(summary)]

        case .retryTranscription:
            guard job.state == .failed, job.allExpectedSegmentsVerified else { return [] }
            job.state = .queued
            job.failureReason = nil
            job.result = nil
            job.updatedAt = now
            return [.persist]

        case .failed(let reason):
            guard !job.state.isTerminal else { return [] }
            job.state = .failed
            job.failureReason = reason
            job.updatedAt = now
            let summary = WatchResultSummary(
                captureID: job.captureID,
                kind: job.manifest?.kind ?? .quickDictation,
                source: job.manifest?.source ?? .watch,
                terminalState: .failed,
                resolvedTitle: job.manifest?.resolvedTitle ?? "Watch Capture",
                durationSeconds: job.manifest?.durationSeconds ?? 0,
                wordCount: 0,
                failureReason: reason,
                updatedAt: now
            )
            job.result = summary
            return [.persist, .publishResult(summary)]
        }
    }

    /// Once the final manifest and every expected verified segment are in
    /// hand, the job becomes `staged`: the durable import receipt goes out
    /// (authorizing the Watch to delete audio), the Watch is told the
    /// capture is imported, and any future gap is repaired via re-request.
    private static func tryCompleteStaging(
        _ job: inout WatchImportJob,
        allowRepair: Bool,
        now: Date
    ) -> [WatchImportEffect] {
        guard job.state == .receiving || job.state == .staged else { return [] }

        if job.allExpectedSegmentsVerified {
            let status = WatchCaptureStatusUpdate(
                captureID: job.captureID,
                phase: .imported,
                updatedAt: now
            )
            if job.state != .staged {
                let receipt = WatchTransferReceipt(
                    subject: .importComplete(captureID: job.captureID),
                    verdict: .accepted,
                    reason: .verified,
                    issuedAt: now
                )
                job.state = .staged
                job.updatedAt = now
                return [.persist, .sendReceipt(receipt), .sendStatus(status)]
            }
            // Already staged: the import dedupes, but the durable import
            // receipt is re-sent when the Watch re-announces (manifest
            // path) — its earlier copy may have been lost in transit, and
            // the Watch cannot delete local audio without it.
            guard allowRepair else { return [] }
            let duplicateReceipt = WatchTransferReceipt(
                subject: .importComplete(captureID: job.captureID),
                verdict: .accepted,
                reason: .duplicateAccepted,
                issuedAt: now
            )
            return [.sendReceipt(duplicateReceipt), .sendStatus(status)]
        }

        // Final manifest known but segments missing → durable repair.
        guard allowRepair else { return [] }
        guard
            job.expectedSegmentCount != nil,
            !job.missingSegmentIndices.isEmpty
        else { return [] }
        return [.sendSegmentReRequest(WatchSegmentReRequest(
            captureID: job.captureID,
            indices: job.missingSegmentIndices,
            issuedAt: now
        ))]
    }
}
