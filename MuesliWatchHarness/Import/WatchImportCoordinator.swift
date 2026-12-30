import Foundation
import SwiftUI
import WatchShared

/// Owns the iPhone side of the harness loop: durable staging, integrity
/// receipts, dedupe, missing-segment repair, serialized (fake) transcription
/// behind a single-engine queue, relaunch recovery of unfinished jobs,
/// simulated remote iPhone Mic control with `WatchRemoteCommandAck`, result
/// publication, and availability context.
@MainActor
final class WatchImportCoordinator: ObservableObject {
    enum SimulatedMicMode: String, CaseIterable, Identifiable {
        case ready = "Ready"
        case recorderBusy = "Busy"
        case unavailable = "Unavailable"

        var id: String { rawValue }

        var readiness: WatchPhoneAvailability.MicrophoneReadiness {
            switch self {
            case .ready: .ready
            case .recorderBusy: .recorderBusy
            case .unavailable: .unavailable
            }
        }
    }

    struct SimulatedRemoteCapture: Equatable {
        let captureID: UUID
        let kind: WatchCaptureKind
        let title: String?
        let startedAt: Date
    }

    @Published private(set) var jobs: [WatchImportJob] = []
    @Published private(set) var isWatchPaired = false
    @Published private(set) var isWatchAppInstalled = false
    @Published private(set) var isWatchReachable = false
    @Published private(set) var activeRemoteCapture: SimulatedRemoteCapture?
    @Published var simulatedMicMode: SimulatedMicMode = .ready {
        didSet {
            publishAvailability()
        }
    }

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
            },
            onRemoteCommandAsync: { command in
                await MainActor.run {
                    guard let coordinator = selfBox.value else {
                        return WatchRemoteCommandAck(
                            commandID: command.commandID,
                            captureID: command.captureID,
                            action: command.action,
                            accepted: false,
                            reason: .engineUnavailable
                        )
                    }
                    return coordinator.executeSimulatedRemoteCommand(command)
                }
            }
        )
        self.importSession = session
        selfBox.value = self

        bridge.receiver = session
        bridge.onWatchStateChanged = { paired, installed, reachable in
            Task { @MainActor in
                guard let coordinator = selfBox.value else { return }
                coordinator.isWatchPaired = paired
                coordinator.isWatchAppInstalled = installed
                coordinator.isWatchReachable = reachable
                coordinator.publishAvailability()
                if reachable {
                    coordinator.publishRecentHistory()
                }
            }
        }
        bridge.onMessageWithReply = { envelope, reply in
            if envelope.type == .remoteCommand,
               let command = try? envelope.decode(WatchRemoteCommand.self)
            {
                Task {
                    let ack = await session.handleRemoteCommand(command)
                    let ackEnvelope = try? WatchTransportEnvelope.encode(ack, type: .remoteCommandAck)
                    reply(ackEnvelope)
                }
            } else {
                session.receive(envelope)
                reply(nil)
            }
        }
        bridge.onMessageDataWithReply = { data, reply in
            guard
                let receiptEnvelope = session.handleIncomingFastFileData(data),
                let replyData = try? WatchFastFileFrame.encodeEnvelope(receiptEnvelope)
            else {
                reply(Data())
                return
            }
            reply(replyData)
        }
        bridge.activate()
        refreshJobs()
        resumeUnfinishedJobsOnLaunch()
        publishAvailability()
    }

    /// Late-binding box used during initialization so escaping handlers
    /// can reach the coordinator once it exists.
    private final class WeakCoordinatorBox<T: AnyObject>: @unchecked Sendable {
        weak var value: T?
    }

    // MARK: - Relaunch Recovery

    /// Resumes any `.staged`, `.queued`, or `.transcribing` jobs persisted from
    /// a prior process run so force-quit / eviction recovery completes every
    /// durably staged capture.
    private func resumeUnfinishedJobsOnLaunch() {
        let resumable = importSession.snapshot.values
            .filter { job in
                switch job.state {
                case .staged, .queued, .transcribing:
                    true
                case .receiving, .completed, .failed:
                    false
                }
            }
            .sorted { $0.updatedAt < $1.updatedAt }

        for job in resumable {
            guard !transcriptionQueue.contains(job.captureID) else { continue }
            transcriptionQueue.append(job.captureID)
            if job.state == .staged {
                importSession.markTranscriptionQueued(captureID: job.captureID)
            }
        }
        processQueueIfIdle()
    }

    // MARK: - Transcription Scheduling (serialized)

    func retryJob(_ captureID: UUID) {
        importSession.retryTranscription(captureID: captureID)
        guard importSession.snapshot[captureID]?.state == .queued else { return }
        if !transcriptionQueue.contains(captureID) {
            transcriptionQueue.append(captureID)
        }
        processQueueIfIdle()
    }

    private func enqueueTranscription(_ captureID: UUID) {
        guard !transcriptionQueue.contains(captureID) else { return }
        transcriptionQueue.append(captureID)
        importSession.markTranscriptionQueued(captureID: captureID)
        processQueueIfIdle()
    }

    private func processQueueIfIdle() {
        guard !isTranscribing, let next = transcriptionQueue.first else { return }
        isTranscribing = true
        publishAvailability()
        importSession.markTranscriptionStarted(captureID: next)

        let importSession = importSession
        let store = store
        let snapshot = importSession.snapshot[next]
        Task {
            try? await Task.sleep(for: FakeTranscriptionService.simulatedLatency)
            if let snapshot {
                let summary = FakeTranscriptionService.transcribe(job: snapshot)
                importSession.finishTranscription(summary)
                if summary.terminalState == .completed {
                    store.deleteStagedSegments(next)
                }
            } else {
                // Preserve any staged segments on failure for inspection/retry.
                importSession.fail(captureID: next, reason: "jobUnavailable")
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                isTranscribing = false
                if !transcriptionQueue.isEmpty {
                    transcriptionQueue.removeFirst()
                }
                publishAvailability()
                processQueueIfIdle()
            }
        }
    }

    // MARK: - Simulated Remote iPhone Capture

    func stopActiveRemoteCapture() {
        guard let active = activeRemoteCapture else { return }
        finishSimulatedRemoteCapture(active)
    }

    func cancelActiveRemoteCapture() {
        guard activeRemoteCapture != nil else { return }
        activeRemoteCapture = nil
        publishAvailability()
    }

    private func executeSimulatedRemoteCommand(
        _ command: WatchRemoteCommand
    ) -> WatchRemoteCommandAck {
        switch command.action {
        case .startRecording:
            if activeRemoteCapture != nil || simulatedMicMode == .recorderBusy {
                return WatchRemoteCommandAck(
                    commandID: command.commandID,
                    captureID: command.captureID,
                    action: command.action,
                    accepted: false,
                    reason: .phoneBusy,
                    availability: currentAvailability()
                )
            }
            if isTranscribing {
                return WatchRemoteCommandAck(
                    commandID: command.commandID,
                    captureID: command.captureID,
                    action: command.action,
                    accepted: false,
                    reason: .engineUnavailable,
                    availability: currentAvailability()
                )
            }
            guard simulatedMicMode == .ready else {
                return WatchRemoteCommandAck(
                    commandID: command.commandID,
                    captureID: command.captureID,
                    action: command.action,
                    accepted: false,
                    reason: .backgroundUnavailable,
                    availability: currentAvailability()
                )
            }

            activeRemoteCapture = SimulatedRemoteCapture(
                captureID: command.captureID,
                kind: command.kind,
                title: command.title,
                startedAt: Date()
            )
            publishAvailability()
            return WatchRemoteCommandAck(
                commandID: command.commandID,
                captureID: command.captureID,
                action: command.action,
                accepted: true,
                reason: .started,
                availability: currentAvailability()
            )

        case .stopRecording:
            guard let active = activeRemoteCapture, active.captureID == command.captureID else {
                return WatchRemoteCommandAck(
                    commandID: command.commandID,
                    captureID: command.captureID,
                    action: command.action,
                    accepted: false,
                    reason: .captureNotFound,
                    availability: currentAvailability()
                )
            }
            finishSimulatedRemoteCapture(active)
            return WatchRemoteCommandAck(
                commandID: command.commandID,
                captureID: command.captureID,
                action: command.action,
                accepted: true,
                reason: .stopped,
                availability: currentAvailability()
            )

        case .cancelRecording:
            guard activeRemoteCapture?.captureID == command.captureID else {
                return WatchRemoteCommandAck(
                    commandID: command.commandID,
                    captureID: command.captureID,
                    action: command.action,
                    accepted: false,
                    reason: .captureNotFound,
                    availability: currentAvailability()
                )
            }
            activeRemoteCapture = nil
            publishAvailability()
            return WatchRemoteCommandAck(
                commandID: command.commandID,
                captureID: command.captureID,
                action: command.action,
                accepted: true,
                reason: .cancelled,
                availability: currentAvailability()
            )
        }
    }

    private func finishSimulatedRemoteCapture(_ active: SimulatedRemoteCapture) {
        activeRemoteCapture = nil
        publishAvailability()

        let duration = max(1, Date().timeIntervalSince(active.startedAt))
        let transcript = """
        [LOCAL PLACEHOLDER — simulated remote iPhone mic] \
        Started remotely from Apple Watch and captured via the paired iPhone \
        microphone (\(active.kind == .meeting ? "meeting" : "quick note"), \
        \(Int(duration))s).
        """
        let summary = WatchResultSummary(
            captureID: active.captureID,
            kind: active.kind,
            source: .watchRemoteIPhone,
            terminalState: .completed,
            resolvedTitle: active.title ?? active.kind.defaultTitle,
            durationSeconds: duration,
            wordCount: transcript.split(separator: " ").count,
            transcriptPreview: transcript
        )
        if let envelope = try? WatchTransportEnvelope.encode(summary, type: .resultSummary) {
            bridge.enqueueReliable(envelope)
        }
    }

    // MARK: - Availability & History Sync

    private func currentAvailability() -> WatchPhoneAvailability {
        let readiness: WatchPhoneAvailability.MicrophoneReadiness
        if activeRemoteCapture != nil {
            readiness = .recorderBusy
        } else if isTranscribing && simulatedMicMode == .ready {
            readiness = .engineBusy
        } else {
            readiness = simulatedMicMode.readiness
        }

        return WatchPhoneAvailability(
            isReachable: isWatchReachable,
            microphoneReadiness: readiness,
            activeCaptureID: activeRemoteCapture?.captureID
        )
    }

    private func publishAvailability() {
        importSession.publishAvailability(currentAvailability())
    }

    private func publishRecentHistory() {
        let summaries = importSession.snapshot.values.compactMap(\.result)
        guard !summaries.isEmpty else { return }
        importSession.publishHistorySync(summaries)
    }

    // MARK: - State

    private func refreshJobs() {
        jobs = Array(importSession.snapshot.values)
            .sorted { $0.updatedAt > $1.updatedAt }
    }
}
