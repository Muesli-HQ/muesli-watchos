import AVFoundation
import Foundation
import SwiftUI
import WatchKit
import WatchShared

/// Owns the Watch capture lifecycle end to end: permission, segmented
/// recording, durable persistence, transfer orchestration, relaunch
/// recovery, and truthful UI state.
@MainActor
final class WatchCaptureCoordinator: ObservableObject {
    @Published private(set) var records: [WatchCaptureRecord] = []
    @Published private(set) var activeRecording: ActiveRecording?
    @Published private(set) var availability: WatchPhoneAvailability?
    @Published private(set) var warnings: [String] = []
    @Published private(set) var permissionDenied = false

    struct ActiveRecording: Equatable {
        let captureID: UUID
        let kind: WatchCaptureKind
        let startedAt: Date
    }

    let store: WatchCaptureStore
    private let bridge: WatchSessionBridge
    private let transferSession: WatchTransferSession
    private var recorder: WatchSegmentedRecorder?
    private var activeStartedAt: Date?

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
                    selfBox.value?.availability = availability
                }
            }
        )
        self.transferSession = session
        selfBox.value = self

        bridge.receiver = session
        bridge.activate()

        refreshRecords()
        updateWarnings()

        // Relaunch recovery: a record still marked `recording` when the app
        // comes back is finalized to its durable segments and queued.
        session.reconcileAfterRelaunch()
    }

    // MARK: - Recording

    func start(kind: WatchCaptureKind) {
        guard activeRecording == nil else { return }
        Task {
            let granted = await Self.requestMicrophonePermission()
            guard granted else {
                permissionDenied = true
                return
            }
            beginRecording(kind: kind)
        }
    }

    func stop() {
        guard let active = activeRecording else { return }
        guard let recorder else {
            activeRecording = nil
            return
        }
        let segmentCount = recorder.stop()
        self.recorder = nil
        activeRecording = nil

        let duration = Date().timeIntervalSince(active.startedAt)
        transferSession.apply(
            .recordingFinished(
                expectedSegmentCount: segmentCount,
                endedAt: Date(),
                durationSeconds: duration
            ),
            captureID: active.captureID
        )
        updateWarnings()
    }

    private func beginRecording(kind: WatchCaptureKind) {
        let record = transferSession.startCapture(kind: kind)
        let recorder = WatchSegmentedRecorder(store: store)
        let transferSession = transferSession
        recorder.onSegmentFinalized = { descriptor in
            // The bytes were written straight into the durable store by the
            // recorder; only the descriptor event is needed here.
            transferSession.apply(.segmentFinalized(descriptor), captureID: descriptor.captureID)
        }
        recorder.onError = { reason in
            transferSession.apply(.failed(reason: reason), captureID: record.id)
        }
        do {
            try recorder.start(captureID: record.id)
            self.recorder = recorder
            activeRecording = ActiveRecording(
                captureID: record.id,
                kind: kind,
                startedAt: Date()
            )
        } catch {
            transferSession.apply(.failed(reason: "sessionStartFailed"), captureID: record.id)
        }
        refreshRecords()
        updateWarnings()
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
        records.filter { $0.state.retainsLocalAudio && $0.state != .recording }.count
    }

    var history: [WatchCaptureRecord] {
        Array(
            records
                .sorted { $0.updatedAt > $1.updatedAt }
                .prefix(WatchResultSummary.watchHistoryLimit)
        )
    }

    private func refreshRecords() {
        records = Array(transferSession.snapshot.values)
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
