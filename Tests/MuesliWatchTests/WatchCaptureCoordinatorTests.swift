import AVFoundation
import Foundation
import WatchShared
import XCTest
@testable import Muesli

final class WatchCaptureCoordinatorTests: XCTestCase {
    private var temporaryRoot: URL!
    private var store: WatchCaptureStore!

    override func setUpWithError() throws {
        temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("WatchCaptureCoordinatorTests-\(UUID().uuidString)", isDirectory: true)
        store = WatchCaptureStore(rootDirectory: temporaryRoot)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temporaryRoot)
    }

    @MainActor
    func testRemoteIPhoneMicNeverSilentlyFallsBackToWatchMicWhenUnavailable() {
        let bridge = WatchSessionBridge()
        let coordinator = WatchCaptureCoordinator(store: store, bridge: bridge)

        XCTAssertFalse(coordinator.canOfferRemoteMicrophone)
        XCTAssertNil(coordinator.activeRecording)

        coordinator.start(kind: .quickDictation, microphone: .iPhone)

        XCTAssertNil(
            coordinator.activeRecording,
            "unavailable iPhone mic must never silently start local Watch recording"
        )
        XCTAssertFalse(coordinator.isStartingRemoteCapture)
        XCTAssertNotNil(coordinator.statusBanner)
        XCTAssertTrue(coordinator.records.isEmpty)
    }

    func testBridgeActivateRemovesLegacyTemporaryOutboxDirectory() throws {
        let legacyOutbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("MuesliWatchOutbox", isDirectory: true)
        try FileManager.default.createDirectory(at: legacyOutbox, withIntermediateDirectories: true)
        let staleFile = legacyOutbox.appendingPathComponent("stale.m4a")
        try Data([0x01, 0x02]).write(to: staleFile)
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacyOutbox.path))

        let bridge = WatchSessionBridge()
        bridge.activate()

        XCTAssertFalse(
            FileManager.default.fileExists(atPath: legacyOutbox.path),
            "legacy temporary MuesliWatchOutbox directory should be removed on activate"
        )
    }

    func testSingleSegmentCaptureEndToEndProducesExpectedSegmentCountOne() throws {
        let hub = MockWatchTransportHub()
        let store = self.store!

        let watchSession = WatchTransferSession(
            sink: hub.makeWatchSink(),
            segmentDataProvider: { captureID, index in
                store.segmentData(captureID, index: index)
            },
            persist: { records in
                for record in records.values {
                    store.save(record: record)
                }
            },
            audioDeletion: { captureID in
                store.deleteAudio(captureID)
            }
        )
        let phoneSession = WatchImportSession(
            sink: hub.makePhoneSink(),
            stageFile: { _, _, _ in true },
            persist: { _ in },
            onResult: { _ in },
            onStaged: { _ in }
        )
        hub.watchReceiver = watchSession
        hub.phoneReceiver = phoneSession

        let backend = InlineMockBackend()
        let recorder = WatchSegmentedRecorder(
            store: store,
            segmentDuration: 10.0,
            backend: backend,
            observeSessionNotifications: false
        )

        let record = watchSession.startCapture(kind: .quickDictation)
        recorder.onSegmentFinalized = { descriptor in
            watchSession.apply(.segmentFinalized(descriptor), captureID: descriptor.captureID)
        }
        try recorder.start(captureID: record.id)
        backend.emitAudio(sampleRate: 16_000, frames: 3200)
        let count = recorder.stop()

        XCTAssertEqual(count, 1)
        watchSession.apply(
            .recordingFinished(expectedSegmentCount: count, endedAt: Date(), durationSeconds: 0.2),
            captureID: record.id
        )

        let phoneJob = try XCTUnwrap(phoneSession.snapshot[record.id])
        XCTAssertEqual(phoneJob.expectedSegmentCount, 1)
        XCTAssertEqual(phoneJob.verifiedSegments.count, 1)
        XCTAssertEqual(phoneJob.state, .staged)

        let watchRecord = try XCTUnwrap(watchSession.snapshot[record.id])
        XCTAssertEqual(watchRecord.state, .imported)
        XCTAssertTrue(watchRecord.importReceiptReceived)
        XCTAssertNil(
            store.segmentData(record.id, index: 0),
            "Watch deletes local segment audio only after durable importComplete receipt"
        )
    }
}

private final class InlineMockBackend: WatchAudioCaptureBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var _isRunning = false
    private var handler: (@Sendable (AVAudioPCMBuffer) -> Void)?

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isRunning
    }

    func configureAndStart(
        tapBufferSize: AVAudioFrameCount,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void
    ) throws {
        lock.lock()
        _isRunning = true
        handler = onBuffer
        lock.unlock()
    }

    func restartAfterRouteChange(
        tapBufferSize: AVAudioFrameCount,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void
    ) throws {}

    func pauseForInterruption() {}

    func resumeAfterInterruption(
        tapBufferSize: AVAudioFrameCount,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void
    ) throws {}

    func resetAndRestartAfterMediaServicesReset(
        tapBufferSize: AVAudioFrameCount,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void
    ) throws {}

    func stopAndDeactivate() {
        lock.lock()
        _isRunning = false
        handler = nil
        lock.unlock()
    }

    func emitAudio(sampleRate: Double, frames: AVAudioFrameCount) {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        ), let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else {
            return
        }
        buffer.frameLength = frames
        if let channel = buffer.floatChannelData?[0] {
            for i in 0..<Int(frames) {
                channel[i] = Float(sin(2.0 * Double.pi * 440.0 * Double(i) / sampleRate) * 0.25)
            }
        }
        lock.lock()
        let callback = handler
        lock.unlock()
        callback?(buffer)
    }
}
