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

    @MainActor
    func testUltraShortRecordingTriggersTooShortHintWithoutPollutingHistory() {
        let backend = InlineMockBackend()
        let coordinator = WatchCaptureCoordinator(
            store: store,
            bridge: WatchSessionBridge(),
            recorderFactory: { store in
                WatchSegmentedRecorder(
                    store: store,
                    segmentDuration: 10.0,
                    minimumDuration: WatchCaptureCoordinator.minimumCaptureDuration,
                    backend: backend,
                    observeSessionNotifications: false
                )
            }
        )

        coordinator.beginWatchRecording(kind: .quickDictation)
        XCTAssertNotNil(coordinator.activeRecording)
        backend.emitAudio(sampleRate: 16_000, frames: 1600) // 0.1s (< 0.35s guard)
        coordinator.stop()

        XCTAssertNil(coordinator.activeRecording)
        XCTAssertEqual(coordinator.statusBanner, "Too short — try again")
        XCTAssertTrue(coordinator.history.isEmpty, "discarded empty taps should not pollute Watch history")
        XCTAssertEqual(coordinator.pendingCount, 0)
    }

    @MainActor
    func testOnDeviceTranscriberReceivesPCMAndUpdatesLiveTranscript() async throws {
        let backend = InlineMockBackend()
        let transcriber = MockWatchTranscriber(finalResult: "Send the summary at three.")
        let coordinator = WatchCaptureCoordinator(
            store: store,
            bridge: WatchSessionBridge(),
            onDeviceTranscriber: transcriber,
            recorderFactory: { store in
                WatchSegmentedRecorder(
                    store: store,
                    segmentDuration: 10.0,
                    minimumDuration: WatchCaptureCoordinator.minimumCaptureDuration,
                    backend: backend,
                    observeSessionNotifications: false
                )
            }
        )

        coordinator.beginWatchRecording(kind: .quickDictation)
        backend.emitAudio(sampleRate: 16_000, frames: 8000) // 0.5s
        transcriber.emitPartial("Send the summary")

        // Give MainActor task a brief tick to absorb partial transcript.
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(coordinator.liveOnWatchTranscript, "Send the summary")

        coordinator.stop()
        try? await Task.sleep(for: .milliseconds(80))

        XCTAssertEqual(coordinator.liveOnWatchTranscript, "Send the summary at three.")
        XCTAssertGreaterThan(transcriber.receivedSampleCount, 0)
        XCTAssertEqual(transcriber.beginCount, 1)
        XCTAssertEqual(transcriber.finishCount, 1)

        let persistedRecord = try XCTUnwrap(coordinator.records.first)
        XCTAssertEqual(persistedRecord.manifest.onWatchTranscript, "Send the summary at three.")
        XCTAssertEqual(persistedRecord.manifest.onWatchEngineIdentifier, "mock-tinyasr")
        XCTAssertEqual(persistedRecord.displayTranscriptPreview, "Send the summary at three.")
    }

    func testFastPathFrameStagesRealRecorderAACSegmentAndRepliesWithReceipt() throws {
        let store = self.store!
        let backend = InlineMockBackend()
        let recorder = WatchSegmentedRecorder(
            store: store,
            segmentDuration: 10.0,
            minimumDuration: 0.1,
            backend: backend,
            observeSessionNotifications: false
        )

        let box = DescriptorBox()
        recorder.onSegmentFinalized = { descriptor in
            box.set(descriptor)
        }
        let captureID = UUID()
        try recorder.start(captureID: captureID)
        backend.emitAudio(sampleRate: 16_000, frames: 6400) // 0.4s
        let count = recorder.stop()
        XCTAssertEqual(count, 1)

        let descriptor = try XCTUnwrap(box.value)
        let segmentBytes = try XCTUnwrap(store.segmentData(captureID, index: 0))
        XCTAssertLessThanOrEqual(segmentBytes.count, WatchFastFileFrame.maxFastPathSegmentBytes)

        let envelope = try WatchTransportEnvelope.encode(descriptor, type: .segmentDescriptor)
        let frame = try WatchFastFileFrame.encode(envelope: envelope, fileData: segmentBytes)

        let hub = MockWatchTransportHub()
        let phoneSession = WatchImportSession(
            sink: hub.makePhoneSink(),
            stageFile: { _, _, _ in true },
            persist: { _ in },
            onResult: { _ in },
            onStaged: { _ in }
        )

        let replyEnvelope = try XCTUnwrap(phoneSession.handleIncomingFastFileData(frame))
        XCTAssertEqual(replyEnvelope.type, .receipt)
        let receipt = try replyEnvelope.decode(WatchTransferReceipt.self)
        XCTAssertEqual(receipt.verdict, .accepted)
        XCTAssertEqual(receipt.reason, .verified)

        let replyData = try WatchFastFileFrame.encodeEnvelope(replyEnvelope)
        let decodedReply = try XCTUnwrap(WatchFastFileFrame.decodeEnvelope(replyData))
        XCTAssertEqual(decodedReply, replyEnvelope)
    }
}

private final class DescriptorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: WatchAudioSegmentDescriptor?

    var value: WatchAudioSegmentDescriptor? {
        lock.lock()
        defer { lock.unlock() }
        return _value
    }

    func set(_ value: WatchAudioSegmentDescriptor) {
        lock.lock()
        _value = value
        lock.unlock()
    }
}

private final class MockWatchTranscriber: WatchOnDeviceTranscribing, @unchecked Sendable {
    let isAvailable = true
    let engineIdentifier = "mock-tinyasr"
    var onPartialTranscript: (@Sendable (String) -> Void)?

    private let lock = NSLock()
    private let finalResult: String?
    private(set) var beginCount = 0
    private(set) var finishCount = 0
    private(set) var cancelCount = 0
    private(set) var receivedSampleCount = 0

    init(finalResult: String?) {
        self.finalResult = finalResult
    }

    func beginSession() {
        lock.lock()
        beginCount += 1
        lock.unlock()
    }

    func feedAudio(samples: [Float]) {
        lock.lock()
        receivedSampleCount += samples.count
        lock.unlock()
    }

    func emitPartial(_ text: String) {
        onPartialTranscript?(text)
    }

    func finishSession() async -> String? {
        lock.withLock {
            finishCount += 1
        }
        return finalResult
    }

    func cancelSession() {
        lock.lock()
        cancelCount += 1
        lock.unlock()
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
