import Foundation
import SwiftUI
import WatchShared

/// Owns the iPhone side of the loop: durable staging, integrity receipts,
/// dedupe, missing-segment repair, serialized (fake) transcription behind
/// a single-engine queue, result publication, and availability context.
@MainActor
final class WatchImportCoordinator: ObservableObject {
    @Published private(set) var jobs: [WatchImportJob] = []
    @Published private(set) var isWatchReachable = false

    private let store: WatchImportStore
    private let bridge: WatchHarnessSessionBridge
    private let importSession: WatchImportSession

    /// Serial transcription queue: imported work waits while the "engine"
    /// is busy, exactly as real Watch imports will queue behind the
    /// iPhone's recorder/transcriber/model arbitration in muesli-ios.
    private var transcriptionQueue: [UUID] = []
    private var isTranscribing = false

    init(
        store: WatchImportStore = WatchImportStore(),
        bridge: WatchHarnessSessionBridge = WatchHarnessSessionBridge()
    ) {
        self.store = store
        self.bridge = bridge

        // Indirection so the session's @Sendable handlers can reach this
        // coordinator only after every stored property is initialized.
        let selfBox = WeakCoordinatorBox<WatchImportCoordinator>()
        let session = WatchImportSession(
            jobs: store.loadAll(),
            sink: bridge,
            stageFile: { captureID, index, data in
                store.stageSegment(captureID, index: index, data: data)
            },
            persist: { jobs in
                store.save(jobs: jobs)
                Task { @MainActor in
                    selfBox.value?.refreshJobs()
                }
            },
            onResult: { _ in },
            onStaged: { captureID in
                Task { @MainActor in
                    selfBox.value?.enqueueTranscription(captureID)
                }
            }
        )
        self.importSession = session
        selfBox.value = self

        bridge.receiver = session
        bridge.onReachabilityChanged = { reachable in
            Task { @MainActor in
                guard let coordinator = selfBox.value else { return }
                coordinator.isWatchReachable = reachable
                coordinator.publishAvailability()
            }
        }
        bridge.activate()
        refreshJobs()
        publishAvailability()
    }

    /// Late-binding box used during initialization so escaping handlers
    /// can reach the coordinator once it exists.
    private final class WeakCoordinatorBox<T: AnyObject>: @unchecked Sendable {
        weak var value: T?
    }

    // MARK: - Transcription scheduling (serialized)

    private func enqueueTranscription(_ captureID: UUID) {
        guard !transcriptionQueue.contains(captureID) else { return }
        transcriptionQueue.append(captureID)
        importSession.markTranscriptionQueued(captureID: captureID)
        processQueueIfIdle()
    }

    private func processQueueIfIdle() {
        guard !isTranscribing, let next = transcriptionQueue.first else { return }
        isTranscribing = true
        importSession.markTranscriptionStarted(captureID: next)

        let importSession = importSession
        let snapshot = importSession.snapshot[next]
        Task {
            try? await Task.sleep(for: FakeTranscriptionService.simulatedLatency)
            if let snapshot {
                importSession.finishTranscription(
                    FakeTranscriptionService.transcribe(job: snapshot)
                )
            } else {
                importSession.fail(captureID: next, reason: "jobUnavailable")
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                isTranscribing = false
                if !transcriptionQueue.isEmpty {
                    transcriptionQueue.removeFirst()
                }
                processQueueIfIdle()
            }
        }
    }

    // MARK: - Availability

    private func publishAvailability() {
        // The harness never records and never runs real inference, so its
        // truthful readiness is a fixed shape; muesli-ios will report real
        // recorder/engine arbitration here.
        importSession.publishAvailability(WatchPhoneAvailability(
            isReachable: isWatchReachable,
            microphoneReadiness: .unavailable,
            activeCaptureID: nil
        ))
    }

    // MARK: - State

    private func refreshJobs() {
        jobs = Array(importSession.snapshot.values)
            .sorted { $0.updatedAt > $1.updatedAt }
    }
}
