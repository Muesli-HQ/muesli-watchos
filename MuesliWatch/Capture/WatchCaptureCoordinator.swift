import AVFoundation
import Foundation
import SwiftUI
import WatchKit
import WatchShared

/// Owns the Watch capture lifecycle end to end: permission, segmented
/// Watch-mic recording, optional remote iPhone-mic control, durable
/// persistence, transfer orchestration, relaunch recovery, and truthful UI state.
@MainActor
final class WatchCaptureCoordinator: ObservableObject {
    enum CaptureMicrophoneSource: String, CaseIterable, Identifiable {
        case watch
        case iPhone

        var id: String { rawValue }

        var title: String {
            switch self {
            case .watch: "Watch"
            case .iPhone: "iPhone"
            }
        }
    }

    struct ActiveRecording: Equatable {
        let captureID: UUID
        let kind: WatchCaptureKind
        let startedAt: Date
        let device: WatchCaptureDevice

        var isRemoteIPhone: Bool {
            device == .pairedIPhoneMicrophone
        }
    }

    @Published private(set) var records: [WatchCaptureRecord] = []
    @Published private(set) var activeRecording: ActiveRecording?
    @Published private(set) var availability: WatchPhoneAvailability?
    @Published private(set) var isPhoneReachable = false
    @Published private(set) var isStartingRemoteCapture = false
    @Published private(set) var isRemoteStopQueued = false
    @Published private(set) var isRecordingInterrupted = false
    @Published private(set) var warnings: [String] = []
    @Published private(set) var permissionDenied = false
    @Published private(set) var statusBanner: String?
    @Published private(set) var remoteFallbackBanner: String?

    let store: WatchCaptureStore
    private let bridge: WatchSessionBridge
    private let transferSession: WatchTransferSession
    private var recorder: WatchSegmentedRecorder?
    private var pendingRemoteStartCaptureID: UUID?
    private var hasReconciledAfterActivation = false

    /// Warn-only thresholds: recording never stops silently, even past the
    /// two-hour qualification envelope.
    private static let lowStorageThresholdBytes: Int64 = 200 * 1024 * 1024
    private static let lowBatteryLevel: Float = 0.2

    init(
        store: WatchCaptureStore = WatchCaptureStore(),
        bridge: WatchSessionBridge = WatchSessionBridge()
    ) {
        self.store = store
        self.bridge = bridge

        // Indirection so the session's @Sendable handlers can reach this
        // coordinator only after every stored property is initialized.
        let selfBox = WeakCoordinatorBox<WatchCaptureCoordinator>()
        let persisted = store.loadAll()
        let session = WatchTransferSession(
            records: persisted,
            sink: bridge,
            segmentDataProvider: { captureID, index in
                store.segmentData(captureID, index: index)
            },
            persist: { records in
                for record in records.values {
                    store.save(record: record)
                }
                store.pruneToHistoryLimit()
                Task { @MainActor in
                    selfBox.value?.refreshRecords()
                }
            },
            audioDeletion: { captureID in
                store.deleteAudio(captureID)
            },
            availability: { availability in
                Task { @MainActor in
                    selfBox.value?.applyPhoneAvailability(availability)
                }
            },
            remoteCommandAck: { ack in
                Task { @MainActor in
                    selfBox.value?.handleRemoteCommandAck(ack)
                }
            }
        )
        self.transferSession = session
        selfBox.value = self

        bridge.segmentFileURLResolver = { captureID, index in
            store.segmentFileURL(captureID, index: index)
        }
        bridge.receiver = session
        bridge.onReachabilityChanged = { reachable in
            Task { @MainActor in
                selfBox.value?.isPhoneReachable = reachable
            }
        }
        // Gate relaunch reconciliation on WCSession activation so
        // `outstandingFileTransfers` is readable and already-in-flight files
        // are not duplicated.
        bridge.onActivated = { inFlightKeys in
            Task { @MainActor in
                selfBox.value?.reconcileOnceAfterActivation(inFlightTransferKeys: inFlightKeys)
            }
        }
        bridge.activate()

        refreshRecords()
        updateWarnings()
    }

    // MARK: - Background Delivery & Relaunch

    func handleWatchConnectivityBackgroundTask() async {
        await bridge.waitForPendingContentDrain()
        refreshRecords()
    }

    private func reconcileOnceAfterActivation(
        inFlightTransferKeys: Set<WatchSegmentTransferKey>
    ) {
        guard !hasReconciledAfterActivation else { return }
        hasReconciledAfterActivation = true
        transferSession.reconcileAfterRelaunch(inFlightTransferKeys: inFlightTransferKeys)
        refreshRecords()
        restoreActiveRemoteRecordingIfNeeded()
    }

    /// If the Watch app relaunched while an iPhone-owned remote capture was
    /// still active on the paired phone, restore its stop/cancel controls.
    private func restoreActiveRemoteRecordingIfNeeded() {
        guard activeRecording == nil else { return }
        guard let activeRemote = transferSession.snapshot.values
            .filter({ $0.isRemoteIPhoneCapture && $0.state == .recording })
            .sorted(by: { $0.updatedAt > $1.updatedAt })
            .first
        else { return }

        if let availability, availability.isReachable, availability.activeCaptureID == nil {
            return
        }
        activeRecording = ActiveRecording(
            captureID: activeRemote.id,
            kind: activeRemote.manifest.kind,
            startedAt: activeRemote.manifest.startedAt,
            device: .pairedIPhoneMicrophone
        )
    }

    // MARK: - Remote Microphone Availability

    /// True ONLY when the paired iPhone reports `canOfferRemoteMicrophone` AND
    /// WatchConnectivity currently sees the phone as reachable.
    var canOfferRemoteMicrophone: Bool {
        guard let availability else { return false }
        return isPhoneReachable && availability.canOfferRemoteMicrophone
    }

    var remoteMicrophoneStatusDescription: String {
        if canOfferRemoteMicrophone {
            return "iPhone mic ready"
        }
        guard let availability else {
            return isPhoneReachable
                ? "Open Muesli on iPhone to enable iPhone mic"
                : "iPhone mic unavailable — iPhone not reachable"
        }
        if !isPhoneReachable || !availability.isReachable {
            return "iPhone mic unavailable — iPhone not reachable"
        }
        if availability.activeCaptureID != nil {
            return "iPhone mic busy — recording active on iPhone"
        }
        switch availability.microphoneReadiness {
        case .ready:
            return "iPhone mic ready"
        case .recorderBusy:
            return "iPhone mic busy — recording in progress"
        case .engineBusy:
            return "iPhone busy — transcription in progress"
        case .microphoneUnauthorized:
            return "Enable Microphone permission on iPhone"
        case .unavailable:
            return "Open Muesli on iPhone to use iPhone mic"
        }
    }

    // MARK: - Capture Lifecycle

    func start(
        kind: WatchCaptureKind,
        microphone: CaptureMicrophoneSource = .watch
    ) {
        guard activeRecording == nil, !isStartingRemoteCapture else { return }
        statusBanner = nil
        remoteFallbackBanner = nil

        switch microphone {
        case .watch:
            Task {
                let granted = await Self.requestMicrophonePermission()
                guard granted else {
                    permissionDenied = true
                    return
                }
                permissionDenied = false
                beginWatchRecording(kind: kind)
            }

        case .iPhone:
            // Never silently fall back to Watch microphone when the user
            // explicitly chose iPhone Mic.
            guard canOfferRemoteMicrophone else {
                statusBanner = remoteMicrophoneStatusDescription
                return
            }
            beginRemoteIPhoneRecording(kind: kind)
        }
    }

    func stop() {
        guard let active = activeRecording else { return }
        if active.isRemoteIPhone {
            stopRemoteCapture()
        } else {
            stopWatchRecording(active)
        }
    }

    func stopRemoteCapture() {
        guard let active = activeRecording, active.isRemoteIPhone else { return }
        statusBanner = nil
        _ = transferSession.stopRemoteCapture(captureID: active.captureID, immediate: true)
    }

    func cancelRemoteCapture() {
        guard let active = activeRecording, active.isRemoteIPhone else { return }
        statusBanner = nil
        _ = transferSession.cancelRemoteCapture(captureID: active.captureID, immediate: true)
    }

    func dismissRemoteFallbackState() {
        remoteFallbackBanner = nil
        if isRemoteStopQueued {
            isRemoteStopQueued = false
            if activeRecording?.isRemoteIPhone == true {
                activeRecording = nil
            }
        }
    }

    // MARK: - Local Watch Microphone Recording

    private func beginWatchRecording(kind: WatchCaptureKind) {
        let record = transferSession.startCapture(kind: kind)
        let recorder = WatchSegmentedRecorder(store: store)
        let transferSession = transferSession
        let captureID = record.id

        recorder.onSegmentFinalized = { descriptor in
            // The bytes were written straight into the durable store by the
            // recorder; only the descriptor event is needed here.
            transferSession.apply(.segmentFinalized(descriptor), captureID: descriptor.captureID)
        }
        recorder.onInterruptionChanged = { [weak self] interrupted in
            Task { @MainActor in
                guard let self, self.activeRecording?.captureID == captureID else { return }
                self.isRecordingInterrupted = interrupted
            }
        }
        recorder.onError = { [weak self] reason in
            transferSession.apply(.failed(reason: reason), captureID: captureID)
            Task { @MainActor in
                guard let self, self.activeRecording?.captureID == captureID else { return }
                self.recorder = nil
                self.activeRecording = nil
                self.isRecordingInterrupted = false
                if reason == "interrupted" {
                    self.statusBanner = "Recording interrupted — saved audio was queued."
                } else {
                    self.statusBanner = "Recording stopped unexpectedly (\(reason))."
                }
                self.refreshRecords()
                self.updateWarnings()
            }
        }
        do {
            try recorder.start(captureID: record.id)
            self.recorder = recorder
            isRecordingInterrupted = false
            activeRecording = ActiveRecording(
                captureID: record.id,
                kind: kind,
                startedAt: Date(),
                device: .watchMicrophone
            )
        } catch {
            transferSession.apply(.failed(reason: "sessionStartFailed"), captureID: record.id)
            statusBanner = "Could not start microphone recording."
        }
        refreshRecords()
        updateWarnings()
    }

    private func stopWatchRecording(_ active: ActiveRecording) {
        guard let recorder else {
            activeRecording = nil
            isRecordingInterrupted = false
            return
        }
        let segmentCount = recorder.stop()
        self.recorder = nil
        activeRecording = nil
        isRecordingInterrupted = false

        let duration = Date().timeIntervalSince(active.startedAt)
        if segmentCount > 0 {
            transferSession.apply(
                .recordingFinished(
                    expectedSegmentCount: segmentCount,
                    endedAt: Date(),
                    durationSeconds: duration
                ),
                captureID: active.captureID
            )
        } else {
            transferSession.apply(.failed(reason: "noAudioCaptured"), captureID: active.captureID)
            statusBanner = "Recording was too short to capture audio."
        }
        refreshRecords()
        updateWarnings()
    }

    // MARK: - Remote iPhone Microphone Recording

    private func beginRemoteIPhoneRecording(kind: WatchCaptureKind) {
        isStartingRemoteCapture = true
        isRemoteStopQueued = false
        remoteFallbackBanner = nil
        let record = transferSession.startRemoteCapture(kind: kind)
        pendingRemoteStartCaptureID = record.id
        // Do NOT enter `activeRecording` here; wait for positive
        // `WatchRemoteCommandAck(accepted: true)` in `handleRemoteCommandAck`.
        refreshRecords()
    }

    private func applyPhoneAvailability(_ availability: WatchPhoneAvailability) {
        self.availability = availability
        if let active = activeRecording,
           active.isRemoteIPhone,
           isRemoteStopQueued,
           availability.isReachable,
           availability.activeCaptureID == nil
        {
            activeRecording = nil
            isRemoteStopQueued = false
            remoteFallbackBanner = nil
        }
    }

    private func handleRemoteCommandAck(_ ack: WatchRemoteCommandAck) {
        refreshRecords()

        switch ack.action {
        case .startRecording:
            if pendingRemoteStartCaptureID == ack.captureID {
                pendingRemoteStartCaptureID = nil
                isStartingRemoteCapture = false
            }
            if ack.accepted {
                let record = transferSession.snapshot[ack.captureID]
                activeRecording = ActiveRecording(
                    captureID: ack.captureID,
                    kind: record?.manifest.kind ?? .quickDictation,
                    startedAt: record?.manifest.startedAt ?? Date(),
                    device: .pairedIPhoneMicrophone
                )
                isRemoteStopQueued = false
                statusBanner = nil
                remoteFallbackBanner = nil
            } else {
                if activeRecording?.captureID == ack.captureID {
                    activeRecording = nil
                }
                statusBanner = Self.remoteRejectionMessage(for: ack.reason)
            }

        case .stopRecording:
            if ack.accepted {
                if activeRecording?.captureID == ack.captureID {
                    activeRecording = nil
                }
                isRemoteStopQueued = false
                remoteFallbackBanner = nil
                statusBanner = "Stopped on iPhone — transcribing…"
            } else if ack.reason == .captureNotFound {
                if activeRecording?.captureID == ack.captureID {
                    activeRecording = nil
                }
                isRemoteStopQueued = false
                remoteFallbackBanner = nil
                statusBanner = "iPhone recording had already finished."
            } else {
                // Reachability dropped; reliable `transferUserInfo` fallback
                // was queued by `WatchTransferSession`.
                isRemoteStopQueued = true
                remoteFallbackBanner =
                    "iPhone unreachable — stop queued. Check iPhone or Live Activity if still recording."
            }

        case .cancelRecording:
            if ack.accepted || ack.reason == .captureNotFound {
                if activeRecording?.captureID == ack.captureID {
                    activeRecording = nil
                }
                isRemoteStopQueued = false
                remoteFallbackBanner = nil
                statusBanner = ack.accepted
                    ? "iPhone recording cancelled."
                    : "iPhone recording had already ended."
            } else {
                isRemoteStopQueued = true
                remoteFallbackBanner =
                    "iPhone unreachable — cancel queued. Check iPhone or Live Activity if still recording."
            }
        }
    }

    private static func remoteRejectionMessage(for reason: WatchRemoteCommandAck.Reason) -> String {
        switch reason {
        case .phoneBusy:
            return "iPhone is already recording."
        case .microphoneUnauthorized:
            return "Enable Microphone permission on iPhone first."
        case .engineUnavailable:
            return "iPhone transcription model is unavailable right now."
        case .backgroundUnavailable:
            return "Could not reach iPhone. Open Muesli on iPhone to use iPhone Mic."
        case .unsupportedSchema:
            return "Update Muesli on iPhone to use remote recording."
        case .captureNotFound:
            return "No matching recording on iPhone."
        case .started, .stopped, .cancelled, .duplicateAccepted:
            return "iPhone mic request could not be completed."
        }
    }

    private static func requestMicrophonePermission() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            return true
        case .denied:
            return false
        case .undetermined:
            return await AVAudioApplication.requestRecordPermission()
        @unknown default:
            return false
        }
    }

    // MARK: - State

    /// Late-binding box used during initialization so escaping handlers
    /// can reach the coordinator once it exists.
    private final class WeakCoordinatorBox<T: AnyObject>: @unchecked Sendable {
        weak var value: T?
    }

    var pendingCount: Int {
        records.filter { $0.retainsLocalAudio && $0.state != .recording }.count
    }

    var history: [WatchCaptureRecord] {
        Array(
            records
                .sorted { $0.updatedAt > $1.updatedAt }
                .prefix(WatchResultSummary.watchHistoryLimit)
        )
    }

    private func refreshRecords() {
        let snapshot = transferSession.snapshot
        records = Array(snapshot.values)

        // If an active remote iPhone capture finished directly on iPhone (or
        // via Smart Stack Live Activity) and pushed its status/result summary,
        // clear the Watch's active remote recording state cleanly.
        if let active = activeRecording,
           active.isRemoteIPhone,
           let record = snapshot[active.captureID],
           record.state != .recording && record.state != .queued
        {
            activeRecording = nil
            isRemoteStopQueued = false
            remoteFallbackBanner = nil
        }
    }

    private func updateWarnings() {
        var next: [String] = []
        if store.availableBytes < Self.lowStorageThresholdBytes {
            next.append("Low storage — transfers may be delayed")
        }
        let device = WKInterfaceDevice.current()
        device.isBatteryMonitoringEnabled = true
        let level = device.batteryLevel
        if level >= 0, level < Self.lowBatteryLevel {
            next.append("Low battery — keep the Watch charged for long recordings")
        }
        warnings = next
    }
}
