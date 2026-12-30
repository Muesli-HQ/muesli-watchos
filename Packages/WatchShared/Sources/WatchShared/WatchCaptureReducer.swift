import Foundation

/// Watch-side capture lifecycle:
/// `recording → queued → transferring → imported → transcribing → completed/failed`.
public enum WatchCaptureState: String, Codable, Sendable, Equatable, CaseIterable {
    case recording
    case queued
    case transferring
    case imported
    case transcribing
    case completed
    case failed

    /// Whether local audio for this capture may still be needed for
    /// (re)transfer. Once the durable import receipt lands, audio is gone.
    public var retainsLocalAudio: Bool {
        switch self {
        case .recording, .queued, .transferring:
            true
        case .imported, .transcribing, .completed, .failed:
            false
        }
    }
}

/// Durable Watch-side record for one capture. Persisted after every event
/// so duplicate callbacks and relaunches are safe.
public struct WatchCaptureRecord: Codable, Sendable, Equatable, Identifiable {
    public var manifest: WatchCaptureManifest
    public var state: WatchCaptureState
    public var segments: [WatchAudioSegmentDescriptor]
    public var acceptedSegmentIndices: Set<Int>
    public var rejectedSegmentIndices: Set<Int>
    public var dispatchedSegmentIndices: Set<Int>
    /// Number of bounded retries triggered after a rejected `.importComplete`
    /// (`reason: .retryLater`) receipt from the iPhone. Reset on relaunch.
    public var manifestRetryCount: Int
    public var importReceiptReceived: Bool
    public var result: WatchResultSummary?
    public var failureReason: String?
    public var updatedAt: Date

    public var id: UUID { manifest.captureID }

    /// Whether this capture is recorded on the paired iPhone microphone
    /// rather than the Watch microphone.
    public var isRemoteIPhoneCapture: Bool {
        manifest.captureDevice == .pairedIPhoneMicrophone
    }

    /// Whether this capture currently retains local audio files on the Watch.
    /// Remote iPhone captures never record local audio on the Watch.
    public var retainsLocalAudio: Bool {
        !isRemoteIPhoneCapture && state.retainsLocalAudio
    }

    public init(manifest: WatchCaptureManifest, now: Date = Date()) {
        self.manifest = manifest
        self.state = .recording
        self.segments = []
        self.acceptedSegmentIndices = []
        self.rejectedSegmentIndices = []
        self.dispatchedSegmentIndices = []
        self.manifestRetryCount = 0
        self.importReceiptReceived = false
        self.result = nil
        self.failureReason = nil
        self.updatedAt = now
    }

    /// Synthesizes a terminal Watch record from a remote-originated or
    /// history-synced `WatchResultSummary`.
    public init(summary: WatchResultSummary) {
        let captureDevice: WatchCaptureDevice =
            summary.source == .watchRemoteIPhone ? .pairedIPhoneMicrophone : .watchMicrophone
        let endedAt = summary.updatedAt
        let startedAt = endedAt.addingTimeInterval(-max(0, summary.durationSeconds))
        self.manifest = WatchCaptureManifest(
            schemaVersion: summary.schemaVersion,
            captureID: summary.captureID,
            kind: summary.kind,
            captureDevice: captureDevice,
            title: summary.resolvedTitle,
            startedAt: startedAt,
            endedAt: endedAt,
            durationSeconds: summary.durationSeconds,
            source: summary.source,
            expectedFinalSegmentCount: nil,
            isFinal: true
        )
        self.state = summary.terminalState == .completed ? .completed : .failed
        self.segments = []
        self.acceptedSegmentIndices = []
        self.rejectedSegmentIndices = []
        self.dispatchedSegmentIndices = []
        self.manifestRetryCount = 0
        self.importReceiptReceived = true
        self.result = summary
        self.failureReason = summary.failureReason
        self.updatedAt = summary.updatedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        manifest = try container.decode(WatchCaptureManifest.self, forKey: .manifest)
        state = try container.decode(WatchCaptureState.self, forKey: .state)
        segments = try container.decode([WatchAudioSegmentDescriptor].self, forKey: .segments)
        acceptedSegmentIndices = try container.decode(Set<Int>.self, forKey: .acceptedSegmentIndices)
        rejectedSegmentIndices = try container.decode(Set<Int>.self, forKey: .rejectedSegmentIndices)
        dispatchedSegmentIndices =
            try container.decodeIfPresent(Set<Int>.self, forKey: .dispatchedSegmentIndices) ?? []
        manifestRetryCount =
            try container.decodeIfPresent(Int.self, forKey: .manifestRetryCount) ?? 0
        importReceiptReceived = try container.decode(Bool.self, forKey: .importReceiptReceived)
        result = try container.decodeIfPresent(WatchResultSummary.self, forKey: .result)
        failureReason = try container.decodeIfPresent(String.self, forKey: .failureReason)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
    }

    /// Indices whose files still lack an accepted receipt from the phone.
    public var pendingTransferIndices: [Int] {
        segments
            .map(\.index)
            .filter { !acceptedSegmentIndices.contains($0) }
            .sorted()
    }

    /// Finalized indices that have neither been accepted nor dispatched for
    /// transfer yet.
    public var undispatchedTransferIndices: [Int] {
        segments
            .map(\.index)
            .filter {
                !acceptedSegmentIndices.contains($0) && !dispatchedSegmentIndices.contains($0)
            }
            .sorted()
    }

    /// Whether the final manifest is declared and every expected segment
    /// has an accepted receipt (or the capture is a valid text-only on-Watch
    /// capture requiring no audio segments).
    public var allSegmentsAccepted: Bool {
        if manifest.isTextOnlyOnWatchCapture {
            return true
        }
        guard
            manifest.isFinal,
            let expected = manifest.expectedFinalSegmentCount,
            expected > 0
        else { return false }
        return (0..<expected).allSatisfy { acceptedSegmentIndices.contains($0) }
    }

    /// Best available bounded transcript preview for Watch UI: prefers the
    /// authoritative iPhone `result?.transcriptPreview` once available,
    /// falling back to the local `manifest.onWatchTranscript` while syncing.
    public var displayTranscriptPreview: String {
        if let resultPreview = result?.transcriptPreview, !resultPreview.isEmpty {
            return resultPreview
        }
        guard let local = manifest.onWatchTranscript, !local.isEmpty else {
            return ""
        }
        return WatchResultSummary.bounded(local, kind: manifest.kind)
    }
}

public enum WatchCaptureEvent: Sendable, Equatable {
    /// A segment was durably written on the Watch.
    case segmentFinalized(WatchAudioSegmentDescriptor)
    /// Recording stopped; the final manifest pins the expected count and
    /// optionally attaches an on-Watch local transcript for instant feedback.
    case recordingFinished(
        expectedSegmentCount: Int,
        endedAt: Date,
        durationSeconds: Double,
        onWatchTranscript: String? = nil,
        onWatchEngineIdentifier: String? = nil
    )
    /// A transfer attempt left the Watch (progress signal only).
    case segmentTransferScheduled(index: Int)
    /// The iPhone answered a transfer or import step.
    case receipt(WatchTransferReceipt)
    /// The iPhone answered a remote iPhone-microphone control command.
    case remoteCommandAck(WatchRemoteCommandAck)
    /// The iPhone reports downstream progress (imported/transcribing).
    case statusUpdate(WatchCaptureStatusUpdate)
    /// Terminal result from the iPhone.
    case resultReceived(WatchResultSummary)
    /// The iPhone asked for segments to be resent.
    case segmentReRequest(WatchSegmentReRequest)
    /// Recording-level failure (interrupted, storage, session error).
    case failed(reason: String)
    /// Process relaunch reconciliation. `activeTransferIndices` lists
    /// segment indices already in flight with Watch Connectivity so they
    /// are not re-enqueued.
    case relaunch(now: Date, activeTransferIndices: Set<Int> = [])
}

/// Side effects the caller must perform. Reducers never touch I/O.
public enum WatchCaptureEffect: Sendable, Equatable {
    case persist
    /// Send (or resend) the manifest over the reliable channel.
    case sendManifest(captureID: UUID)
    /// Send (or resend) one audio segment file plus its descriptor.
    case sendSegment(captureID: UUID, index: Int)
    /// Durable import receipt received — local audio may be deleted.
    case deleteLocalAudio(captureID: UUID)
}

public enum WatchCaptureReducer {
    public static func reduce(
        _ record: inout WatchCaptureRecord,
        _ event: WatchCaptureEvent,
        now: Date = Date()
    ) -> [WatchCaptureEffect] {
        switch event {
        case .segmentFinalized(let descriptor):
            guard !record.isRemoteIPhoneCapture else { return [] }
            guard record.state == .recording else { return [] }
            guard descriptor.captureID == record.id else { return [] }
            // Idempotent: a duplicate finalize callback for the same index
            // is ignored.
            guard !record.segments.contains(where: { $0.index == descriptor.index }) else {
                return []
            }
            record.segments.append(descriptor)
            record.segments.sort { $0.index < $1.index }
            record.dispatchedSegmentIndices.insert(descriptor.index)
            record.updatedAt = now
            return [.persist, .sendSegment(captureID: record.id, index: descriptor.index)]

        case .recordingFinished(
            let expected,
            let endedAt,
            let duration,
            let onWatchTranscript,
            let onWatchEngineIdentifier
        ):
            guard !record.isRemoteIPhoneCapture else { return [] }
            guard record.state == .recording || record.state == .queued else { return [] }
            record.manifest.isFinal = true
            record.manifest.endedAt = endedAt
            record.manifest.durationSeconds = duration
            record.manifest.expectedFinalSegmentCount = expected
            if let onWatchTranscript {
                let trimmed = onWatchTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
                record.manifest.onWatchTranscript = trimmed.isEmpty ? nil : trimmed
            }
            if let onWatchEngineIdentifier {
                record.manifest.onWatchEngineIdentifier = onWatchEngineIdentifier
            }
            // Recording is over: the record now lives in delivery states.
            record.state = record.acceptedSegmentIndices.isEmpty ? .queued : .transferring
            let unsent = record.undispatchedTransferIndices
            record.dispatchedSegmentIndices.formUnion(unsent)
            record.updatedAt = now
            var effects: [WatchCaptureEffect] = [.persist, .sendManifest(captureID: record.id)]
            effects.append(contentsOf: unsent.map { .sendSegment(captureID: record.id, index: $0) })
            return effects

        case .segmentTransferScheduled(let index):
            guard record.segments.contains(where: { $0.index == index }) else { return [] }
            let inserted = record.dispatchedSegmentIndices.insert(index).inserted
            let next = nextDeliveryState(record)
            guard inserted || next != record.state else { return [] }
            record.state = next
            record.updatedAt = now
            return [.persist]

        case .receipt(let receipt):
            return applyReceipt(receipt, to: &record, now: now)

        case .remoteCommandAck(let ack):
            return applyRemoteCommandAck(ack, to: &record, now: now)

        case .statusUpdate(let update):
            guard update.captureID == record.id else { return [] }
            // Status updates never move the record backwards, and never
            // override a terminal result.
            guard record.state != .completed, record.state != .failed else { return [] }
            let next: WatchCaptureState
            switch update.phase {
            case .imported:
                next = .imported
            case .transcribing:
                next = .transcribing
            }
            guard next.rank > record.state.rank else { return [] }
            record.state = next
            record.updatedAt = now
            return [.persist]

        case .resultReceived(let summary):
            guard summary.captureID == record.id else { return [] }
            let canUpgradeFailedRetry =
                record.state == .failed
                && summary.terminalState == .completed
                && (record.importReceiptReceived || record.isRemoteIPhoneCapture)
                && (record.result == nil || summary.updatedAt >= record.result!.updatedAt)
            // Idempotent: terminal states absorb duplicate results, except a
            // newer completed result from an iPhone-side retry of a failed job.
            guard (record.state != .completed && record.state != .failed) || canUpgradeFailedRetry else {
                return []
            }
            record.result = summary
            record.state = summary.terminalState == .completed ? .completed : .failed
            record.failureReason = summary.terminalState == .completed ? nil : summary.failureReason
            if record.isRemoteIPhoneCapture {
                record.manifest.isFinal = true
                record.manifest.endedAt = record.manifest.endedAt ?? summary.updatedAt
                if summary.durationSeconds > 0 {
                    record.manifest.durationSeconds = summary.durationSeconds
                }
                if record.manifest.title == nil {
                    record.manifest.title = summary.resolvedTitle
                }
            }
            record.updatedAt = now
            return [.persist]

        case .segmentReRequest(let request):
            guard request.captureID == record.id else { return [] }
            guard record.retainsLocalAudio else { return [] }
            let known = Set(record.segments.map(\.index))
            let resend = request.indices.filter { known.contains($0) }
            guard !resend.isEmpty else { return [] }
            // Force retransfer: clear prior acceptance for those indices.
            record.acceptedSegmentIndices.subtract(resend)
            record.rejectedSegmentIndices.subtract(resend)
            record.dispatchedSegmentIndices.formUnion(resend)
            record.updatedAt = now
            return [.persist] + resend.map { .sendSegment(captureID: record.id, index: $0) }

        case .failed(let reason):
            guard record.state != .completed, record.state != .failed else { return [] }
            if record.isRemoteIPhoneCapture {
                record.state = .failed
                record.failureReason = reason
                record.updatedAt = now
                return [.persist]
            }
            // A recording that already has segments still attempts delivery;
            // only pre-audio failures go terminal here.
            if record.state == .recording, record.segments.isEmpty {
                record.state = .failed
                record.failureReason = reason
                record.updatedAt = now
                return [.persist]
            }
            if record.state == .recording {
                // Preserve what we have: finalize and queue it.
                record.manifest.isFinal = true
                record.manifest.endedAt = record.manifest.endedAt ?? now
                record.manifest.expectedFinalSegmentCount =
                    record.manifest.expectedFinalSegmentCount ?? record.segments.count
                record.state = record.acceptedSegmentIndices.isEmpty ? .queued : .transferring
                let unsent = record.undispatchedTransferIndices
                record.dispatchedSegmentIndices.formUnion(unsent)
                record.updatedAt = now
                return [.persist, .sendManifest(captureID: record.id)]
                    + unsent.map { .sendSegment(captureID: record.id, index: $0) }
            }
            record.state = .failed
            record.failureReason = reason
            record.updatedAt = now
            return [.persist]

        case .relaunch(let relaunchNow, let activeTransferIndices):
            return reconcileAfterRelaunch(
                &record,
                now: relaunchNow,
                activeTransferIndices: activeTransferIndices
            )
        }
    }

    // MARK: - Receipts

    private static func applyReceipt(
        _ receipt: WatchTransferReceipt,
        to record: inout WatchCaptureRecord,
        now: Date
    ) -> [WatchCaptureEffect] {
        switch receipt.subject {
        case .segment(let captureID, let index):
            guard captureID == record.id else { return [] }
            switch receipt.verdict {
            case .accepted:
                // Idempotent: duplicate acceptances are absorbed.
                guard !record.acceptedSegmentIndices.contains(index) else { return [] }
                record.acceptedSegmentIndices.insert(index)
                record.rejectedSegmentIndices.remove(index)
                record.state = nextDeliveryState(record)
                record.updatedAt = now
                return [.persist]

            case .rejected:
                // Rejections always trigger a resend while we still hold
                // the audio — integrity mismatches and retryLater are both
                // recoverable by retransfer.
                guard record.retainsLocalAudio else { return [] }
                guard record.segments.contains(where: { $0.index == index }) else { return [] }
                record.rejectedSegmentIndices.insert(index)
                record.acceptedSegmentIndices.remove(index)
                record.dispatchedSegmentIndices.insert(index)
                record.updatedAt = now
                return [.persist, .sendSegment(captureID: record.id, index: index)]
            }

        case .importComplete(let captureID):
            guard captureID == record.id else { return [] }
            if receipt.verdict == .rejected {
                guard
                    receipt.reason == .retryLater,
                    !record.importReceiptReceived,
                    !record.isRemoteIPhoneCapture,
                    record.manifest.isFinal,
                    record.state == .queued || record.state == .transferring,
                    record.manifestRetryCount < Self.maxManifestRetries
                else {
                    return []
                }
                record.manifestRetryCount += 1
                record.updatedAt = now
                return [.persist, .sendManifest(captureID: record.id)]
            }
            // The durable import receipt: idempotent, and the only event
            // that authorizes local audio deletion.
            guard !record.importReceiptReceived else { return [] }
            record.importReceiptReceived = true
            if record.state.rank < WatchCaptureState.imported.rank {
                record.state = .imported
            }
            record.updatedAt = now
            if record.isRemoteIPhoneCapture {
                return [.persist]
            }
            return [.persist, .deleteLocalAudio(captureID: record.id)]
        }
    }

    // MARK: - Remote Command Acknowledgements

    private static func applyRemoteCommandAck(
        _ ack: WatchRemoteCommandAck,
        to record: inout WatchCaptureRecord,
        now: Date
    ) -> [WatchCaptureEffect] {
        guard ack.captureID == record.id else { return [] }
        guard record.isRemoteIPhoneCapture else { return [] }
        guard record.state != .completed else { return [] }

        switch ack.action {
        case .startRecording:
            guard record.state == .queued else { return [] }
            if ack.accepted {
                record.state = .recording
                record.failureReason = nil
                record.updatedAt = now
                return [.persist]
            } else {
                record.state = .failed
                record.failureReason = ack.reason.rawValue
                record.updatedAt = now
                return [.persist]
            }

        case .stopRecording:
            guard record.state == .recording || record.state == .queued else { return [] }
            if ack.accepted {
                record.manifest.isFinal = true
                record.manifest.endedAt = record.manifest.endedAt ?? now
                record.state = .imported
                record.updatedAt = now
                return [.persist]
            }
            if ack.reason == .captureNotFound {
                record.state = .failed
                record.failureReason = ack.reason.rawValue
                record.updatedAt = now
                return [.persist]
            }
            // Transient reachability or busy errors leave the capture alive
            // so a fallback reliable stop or iPhone-side stop can still finish.
            return []

        case .cancelRecording:
            guard record.state != .failed else { return [] }
            if ack.accepted {
                record.manifest.isFinal = true
                record.manifest.endedAt = record.manifest.endedAt ?? now
                record.state = .failed
                record.failureReason = WatchRemoteCommandAck.Reason.cancelled.rawValue
                record.updatedAt = now
                return [.persist]
            }
            if ack.reason == .captureNotFound {
                record.state = .failed
                record.failureReason = ack.reason.rawValue
                record.updatedAt = now
                return [.persist]
            }
            return []
        }
    }

    private static func nextDeliveryState(_ record: WatchCaptureRecord) -> WatchCaptureState {
        switch record.state {
        case .recording:
            // Segment acceptances during recording never leave .recording;
            // delivery states only begin once the final manifest lands.
            return .recording
        case .queued, .transferring:
            return record.acceptedSegmentIndices.isEmpty ? .queued : .transferring
        case .imported, .transcribing, .completed, .failed:
            return record.state
        }
    }

    /// Maximum consecutive manifest retries triggered by `.importComplete`
    /// rejections (`reason: .retryLater`) before pausing until next relaunch.
    public static let maxManifestRetries = 3

    /// Relaunch reconciliation: a local Watch record still marked `recording`
    /// when the process comes back means the recording died with the process.
    /// The durable segments on disk are preserved, the manifest is finalized
    /// to them, and any segment not already in flight is queued for delivery.
    private static func reconcileAfterRelaunch(
        _ record: inout WatchCaptureRecord,
        now: Date,
        activeTransferIndices: Set<Int>
    ) -> [WatchCaptureEffect] {
        if record.isRemoteIPhoneCapture {
            switch record.state {
            case .queued:
                record.state = .failed
                record.failureReason = "interrupted"
                record.updatedAt = now
                return [.persist]
            case .recording, .transferring, .imported, .transcribing, .completed, .failed:
                return []
            }
        }

        switch record.state {
        case .recording:
            guard !record.segments.isEmpty else {
                record.state = .failed
                record.failureReason = "interrupted"
                record.updatedAt = now
                return [.persist]
            }
            record.manifest.isFinal = true
            record.manifest.endedAt = record.manifest.endedAt ?? now
            record.manifest.expectedFinalSegmentCount =
                record.manifest.expectedFinalSegmentCount ?? record.segments.count
            record.state = record.acceptedSegmentIndices.isEmpty ? .queued : .transferring
            let toSend = record.pendingTransferIndices.filter { !activeTransferIndices.contains($0) }
            record.dispatchedSegmentIndices = Set(toSend).union(activeTransferIndices)
            record.manifestRetryCount = 0
            record.updatedAt = now
            return [.persist, .sendManifest(captureID: record.id)]
                + toSend.map { .sendSegment(captureID: record.id, index: $0) }

        case .queued, .transferring:
            // Resume delivery of anything unacknowledged and not already in flight.
            let toSend = record.pendingTransferIndices.filter { !activeTransferIndices.contains($0) }
            record.dispatchedSegmentIndices = Set(toSend).union(activeTransferIndices)
            record.manifestRetryCount = 0
            record.updatedAt = now
            var effects: [WatchCaptureEffect] = [.persist]
            if record.manifest.isFinal {
                effects.append(.sendManifest(captureID: record.id))
            }
            effects.append(contentsOf: toSend.map { .sendSegment(captureID: record.id, index: $0) })
            return effects

        case .imported, .transcribing, .completed, .failed:
            return []
        }
    }
}

private extension WatchCaptureState {
    /// Ordering used to keep status updates monotonic.
    var rank: Int {
        switch self {
        case .recording: 0
        case .queued: 1
        case .transferring: 2
        case .imported: 3
        case .transcribing: 4
        case .completed: 5
        case .failed: 5
        }
    }
}
