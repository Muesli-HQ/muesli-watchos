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
    public var importReceiptReceived: Bool
    public var result: WatchResultSummary?
    public var failureReason: String?
    public var updatedAt: Date

    public var id: UUID { manifest.captureID }

    public init(manifest: WatchCaptureManifest, now: Date = Date()) {
        self.manifest = manifest
        self.state = .recording
        self.segments = []
        self.acceptedSegmentIndices = []
        self.rejectedSegmentIndices = []
        self.importReceiptReceived = false
        self.result = nil
        self.failureReason = nil
        self.updatedAt = now
    }

    /// Indices whose files should be (re)sent to the phone: everything
    /// finalized that has no accepted receipt yet.
    public var pendingTransferIndices: [Int] {
        segments
            .map(\.index)
            .filter { !acceptedSegmentIndices.contains($0) }
            .sorted()
    }

    /// Whether the final manifest is declared and every expected segment
    /// has an accepted receipt.
    public var allSegmentsAccepted: Bool {
        guard
            manifest.isFinal,
            let expected = manifest.expectedFinalSegmentCount
        else { return false }
        return acceptedSegmentIndices.count >= expected
    }
}

public enum WatchCaptureEvent: Sendable, Equatable {
    /// A segment was durably written on the Watch.
    case segmentFinalized(WatchAudioSegmentDescriptor)
    /// Recording stopped; the final manifest pins the expected count.
    case recordingFinished(expectedSegmentCount: Int, endedAt: Date, durationSeconds: Double)
    /// A transfer attempt left the Watch (progress signal only).
    case segmentTransferScheduled(index: Int)
    /// The iPhone answered.
    case receipt(WatchTransferReceipt)
    /// The iPhone reports downstream progress (imported/transcribing).
    case statusUpdate(WatchCaptureStatusUpdate)
    /// Terminal result from the iPhone.
    case resultReceived(WatchResultSummary)
    /// The iPhone asked for segments to be resent.
    case segmentReRequest(WatchSegmentReRequest)
    /// Recording-level failure (interrupted, storage, session error).
    case failed(reason: String)
    /// Process relaunch reconciliation.
    case relaunch(now: Date)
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
            guard record.state == .recording else { return [] }
            guard descriptor.captureID == record.id else { return [] }
            // Idempotent: a duplicate finalize callback for the same index
            // is ignored.
            guard !record.segments.contains(where: { $0.index == descriptor.index }) else {
                return []
            }
            record.segments.append(descriptor)
            record.segments.sort { $0.index < $1.index }
            record.updatedAt = now
            return [.persist, .sendSegment(captureID: record.id, index: descriptor.index)]

        case .recordingFinished(let expected, let endedAt, let duration):
            guard record.state == .recording || record.state == .queued else { return [] }
            record.manifest.isFinal = true
            record.manifest.endedAt = endedAt
            record.manifest.durationSeconds = duration
            record.manifest.expectedFinalSegmentCount = expected
            // Recording is over: the record now lives in delivery states.
            record.state = record.acceptedSegmentIndices.isEmpty ? .queued : .transferring
            record.updatedAt = now
            var effects: [WatchCaptureEffect] = [.persist, .sendManifest(captureID: record.id)]
            effects.append(contentsOf: resendEffects(for: record))
            return effects

        case .segmentTransferScheduled(let index):
            guard record.segments.contains(where: { $0.index == index }) else { return [] }
            let next = nextDeliveryState(record)
            guard next != record.state else { return [] }
            record.state = next
            record.updatedAt = now
            return [.persist]

        case .receipt(let receipt):
            return applyReceipt(receipt, to: &record, now: now)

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
            // Idempotent: terminal states absorb duplicate results.
            guard record.state != .completed, record.state != .failed else { return [] }
            record.result = summary
            record.state = summary.terminalState == .completed ? .completed : .failed
            record.failureReason = summary.failureReason
            record.updatedAt = now
            return [.persist]

        case .segmentReRequest(let request):
            guard request.captureID == record.id else { return [] }
            guard record.state.retainsLocalAudio else { return [] }
            let known = Set(record.segments.map(\.index))
            let resend = request.indices.filter { known.contains($0) }
            guard !resend.isEmpty else { return [] }
            // Force retransfer: clear prior acceptance for those indices.
            record.acceptedSegmentIndices.subtract(resend)
            record.rejectedSegmentIndices.subtract(resend)
            record.updatedAt = now
            return [.persist] + resend.map { .sendSegment(captureID: record.id, index: $0) }

        case .failed(let reason):
            guard record.state != .completed, record.state != .failed else { return [] }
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
                record.state = .queued
                record.updatedAt = now
                return [.persist, .sendManifest(captureID: record.id)]
                    + resendEffects(for: record)
            }
            record.state = .failed
            record.failureReason = reason
            record.updatedAt = now
            return [.persist]

        case .relaunch(let relaunchNow):
            return reconcileAfterRelaunch(&record, now: relaunchNow)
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
                guard record.state.retainsLocalAudio else { return [] }
                guard record.segments.contains(where: { $0.index == index }) else { return [] }
                record.rejectedSegmentIndices.insert(index)
                record.acceptedSegmentIndices.remove(index)
                record.updatedAt = now
                return [.persist, .sendSegment(captureID: record.id, index: index)]
            }

        case .importComplete(let captureID):
            guard captureID == record.id else { return [] }
            guard receipt.verdict == .accepted else { return [] }
            // The durable import receipt: idempotent, and the only event
            // that authorizes local audio deletion.
            guard !record.importReceiptReceived else { return [] }
            record.importReceiptReceived = true
            if record.state.rank < WatchCaptureState.imported.rank {
                record.state = .imported
            }
            record.updatedAt = now
            return [.persist, .deleteLocalAudio(captureID: record.id)]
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

    private static func resendEffects(for record: WatchCaptureRecord) -> [WatchCaptureEffect] {
        record.pendingTransferIndices.map { .sendSegment(captureID: record.id, index: $0) }
    }

    /// Relaunch reconciliation: a record still marked `recording` when the
    /// process comes back means the recording died with the process. The
    /// durable segments on disk are preserved, the manifest is finalized to
    /// them, and the capture is queued for delivery.
    private static func reconcileAfterRelaunch(
        _ record: inout WatchCaptureRecord,
        now: Date
    ) -> [WatchCaptureEffect] {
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
            record.state = .queued
            record.updatedAt = now
            return [.persist, .sendManifest(captureID: record.id)]
                + resendEffects(for: record)

        case .queued, .transferring:
            // Resume delivery of anything unacknowledged.
            var effects: [WatchCaptureEffect] = [.persist]
            if record.manifest.isFinal {
                effects.append(.sendManifest(captureID: record.id))
            }
            effects.append(contentsOf: resendEffects(for: record))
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
