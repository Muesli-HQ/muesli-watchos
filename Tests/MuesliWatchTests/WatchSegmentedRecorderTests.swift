import AVFoundation
import Foundation
import WatchShared
import XCTest
@testable import Muesli

final class WatchSegmentedRecorderTests: XCTestCase {
    private var temporaryRoot: URL!
    private var store: WatchCaptureStore!

    override func setUpWithError() throws {
        temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("WatchSegmentedRecorderTests-\(UUID().uuidString)", isDirectory: true)
        store = WatchCaptureStore(rootDirectory: temporaryRoot)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temporaryRoot)
    }

    // MARK: - Segment Counting & Invariants

    func testStopWhenUnstartedReturnsZeroAndEmitsNothing() {
        let backend = MockAudioCaptureBackend()
        let recorder = WatchSegmentedRecorder(
            store: store,
            segmentDuration: 1.0,
            backend: backend,
            observeSessionNotifications: false
        )
        let collector = RecorderEventCollector()
        recorder.onSegmentFinalized = { collector.recordSegment($0) }
        recorder.onError = { collector.recordError($0) }

        let count = recorder.stop()

        XCTAssertEqual(count, 0)
        XCTAssertTrue(collector.segments.isEmpty)
        XCTAssertTrue(collector.errors.isEmpty)
        XCTAssertEqual(backend.stopCount, 0)
    }

    func testStartThenImmediateStopWithZeroFramesReturnsZero() throws {
        let backend = MockAudioCaptureBackend()
        let recorder = WatchSegmentedRecorder(
            store: store,
            segmentDuration: 1.0,
            backend: backend,
            observeSessionNotifications: false
        )
        let collector = RecorderEventCollector()
        recorder.onSegmentFinalized = { collector.recordSegment($0) }
        recorder.onError = { collector.recordError($0) }

        let captureID = UUID()
        try recorder.start(captureID: captureID)
        let count = recorder.stop()

        XCTAssertEqual(count, 0)
        XCTAssertTrue(collector.segments.isEmpty)
        XCTAssertTrue(collector.errors.isEmpty)
        XCTAssertNil(
            store.segmentData(captureID, index: 0),
            "empty segment file should be removed when zero audio frames were written"
        )
    }

    func testSingleSegmentRecordingReturnsOneAndWritesValidAAC() throws {
        let backend = MockAudioCaptureBackend()
        let recorder = WatchSegmentedRecorder(
            store: store,
            segmentDuration: 5.0,
            backend: backend,
            observeSessionNotifications: false
        )
        let collector = RecorderEventCollector()
        recorder.onSegmentFinalized = { collector.recordSegment($0) }
        recorder.onError = { collector.recordError($0) }

        let captureID = UUID()
        try recorder.start(captureID: captureID)
        XCTAssertTrue(recorder.isRecording)

        // Feed 0.4s of 48 kHz mono Float32 audio (tests resampling to 16 kHz AAC).
        backend.emitSineWave(sampleRate: 48_000, duration: 0.4, chunkFrames: 4800)

        let count = recorder.stop()

        XCTAssertEqual(count, 1, "single-segment recording must return 1, never 0")
        XCTAssertFalse(recorder.isRecording)
        XCTAssertTrue(collector.errors.isEmpty)
        XCTAssertEqual(collector.segments.count, 1)

        let descriptor = try XCTUnwrap(collector.segments.first)
        XCTAssertEqual(descriptor.captureID, captureID)
        XCTAssertEqual(descriptor.index, 0)
        XCTAssertTrue(descriptor.isFinal)
        XCTAssertGreaterThan(descriptor.byteCount, 0)
        XCTAssertEqual(descriptor.format.container, "m4a")
        XCTAssertEqual(descriptor.format.codec, "aac-lc")
        XCTAssertEqual(descriptor.format.channelCount, 1)
        XCTAssertEqual(descriptor.format.sampleRateHz, 16_000, accuracy: 1.0)

        let onDiskData = try XCTUnwrap(store.segmentData(captureID, index: 0))
        XCTAssertEqual(onDiskData.count, descriptor.byteCount)
        XCTAssertEqual(WatchIntegrity.sha256Hex(onDiskData), descriptor.sha256Hex)

        let readableFile = try AVAudioFile(forReading: store.segmentFileURL(captureID, index: 0))
        XCTAssertGreaterThan(readableFile.length, 0)
    }

    func testMultiSegmentRotationReturnsExactCountWithoutStoppingBackend() throws {
        let backend = MockAudioCaptureBackend()
        let recorder = WatchSegmentedRecorder(
            store: store,
            segmentDuration: 0.5,
            backend: backend,
            observeSessionNotifications: false
        )
        let collector = RecorderEventCollector()
        recorder.onSegmentFinalized = { collector.recordSegment($0) }
        recorder.onError = { collector.recordError($0) }

        let captureID = UUID()
        try recorder.start(captureID: captureID)

        // Feed 1.3s at 48 kHz in 0.1s buffers -> rotates after ~0.5s and ~1.0s,
        // leaving ~0.3s in segment 2 when stop() runs.
        backend.emitSineWave(sampleRate: 48_000, duration: 1.3, chunkFrames: 4800)

        let count = recorder.stop()

        XCTAssertEqual(count, 3)
        XCTAssertEqual(collector.segments.count, 3)
        XCTAssertTrue(collector.errors.isEmpty)
        XCTAssertEqual(backend.startCount, 1, "rotation must never stop/restart audio engine")
        XCTAssertEqual(backend.pauseCount, 0)
        XCTAssertEqual(backend.stopCount, 1, "audio session only deactivates on final stop()")

        for idx in 0..<3 {
            let descriptor = collector.segments[idx]
            XCTAssertEqual(descriptor.index, idx)
            XCTAssertEqual(descriptor.isFinal, idx == 2)
            let data = try XCTUnwrap(store.segmentData(captureID, index: idx))
            XCTAssertEqual(data.count, descriptor.byteCount)
            XCTAssertEqual(WatchIntegrity.sha256Hex(data), descriptor.sha256Hex)
            let audioFile = try AVAudioFile(forReading: store.segmentFileURL(captureID, index: idx))
            XCTAssertGreaterThan(audioFile.length, 0)
        }
    }

    // MARK: - Interruption, Route Change & Media Services Recovery

    func testInterruptionBeganSealsSegmentAndShouldResumeOpensNextSegment() throws {
        let backend = MockAudioCaptureBackend()
        let recorder = WatchSegmentedRecorder(
            store: store,
            segmentDuration: 10.0,
            backend: backend,
            observeSessionNotifications: false
        )
        let collector = RecorderEventCollector()
        recorder.onSegmentFinalized = { collector.recordSegment($0) }
        recorder.onError = { collector.recordError($0) }
        recorder.onInterruptionChanged = { collector.recordInterruption($0) }

        let captureID = UUID()
        try recorder.start(captureID: captureID)
        backend.emitSineWave(sampleRate: 48_000, duration: 0.3, chunkFrames: 4800)

        // Simulate phone call / Siri interruption began.
        recorder.handleInterruption(
            typeRawValue: AVAudioSession.InterruptionType.began.rawValue,
            optionsRawValue: 0
        )
        // Wait for async queue to seal segment 0.
        XCTAssertTrue(collector.waitForSegmentCount(1, timeout: 2.0))
        XCTAssertEqual(collector.segments[0].index, 0)
        XCTAssertFalse(collector.segments[0].isFinal)
        XCTAssertEqual(backend.pauseCount, 1)

        // Simulate interruption ended with .shouldResume.
        recorder.handleInterruption(
            typeRawValue: AVAudioSession.InterruptionType.ended.rawValue,
            optionsRawValue: AVAudioSession.InterruptionOptions.shouldResume.rawValue
        )
        XCTAssertTrue(collector.waitForInterruptionResume(timeout: 2.0))
        XCTAssertEqual(backend.resumeCount, 1)

        // Continue recording into segment 1, then stop.
        backend.emitSineWave(sampleRate: 48_000, duration: 0.3, chunkFrames: 4800)
        let count = recorder.stop()

        XCTAssertEqual(count, 2)
        XCTAssertEqual(collector.segments.map(\.index), [0, 1])
        XCTAssertEqual(collector.segments.map(\.isFinal), [false, true])
        XCTAssertTrue(collector.errors.isEmpty)
        XCTAssertNotNil(store.segmentData(captureID, index: 0))
        XCTAssertNotNil(store.segmentData(captureID, index: 1))
    }

    func testInterruptionEndedWithoutShouldResumePreservesSealedSegmentAndReportsError() throws {
        let backend = MockAudioCaptureBackend()
        let recorder = WatchSegmentedRecorder(
            store: store,
            segmentDuration: 10.0,
            backend: backend,
            observeSessionNotifications: false
        )
        let collector = RecorderEventCollector()
        recorder.onSegmentFinalized = { collector.recordSegment($0) }
        recorder.onError = { collector.recordError($0) }

        let captureID = UUID()
        try recorder.start(captureID: captureID)
        backend.emitSineWave(sampleRate: 48_000, duration: 0.3, chunkFrames: 4800)

        recorder.handleInterruption(
            typeRawValue: AVAudioSession.InterruptionType.began.rawValue,
            optionsRawValue: 0
        )
        XCTAssertTrue(collector.waitForSegmentCount(1, timeout: 2.0))

        recorder.handleInterruption(
            typeRawValue: AVAudioSession.InterruptionType.ended.rawValue,
            optionsRawValue: 0
        )
        XCTAssertTrue(collector.waitForErrorCount(1, timeout: 2.0))

        XCTAssertEqual(collector.errors, ["interrupted"])
        XCTAssertEqual(collector.segments.count, 1)
        XCTAssertNotNil(store.segmentData(captureID, index: 0))
        XCTAssertEqual(recorder.stop(), 0, "stop after unrecoverable interruption should not double-finalize")
    }

    func testInterruptionResumeFailurePreservesSealedSegmentAndReportsError() throws {
        let backend = MockAudioCaptureBackend()
        backend.failOnResume = true
        let recorder = WatchSegmentedRecorder(
            store: store,
            segmentDuration: 10.0,
            backend: backend,
            observeSessionNotifications: false
        )
        let collector = RecorderEventCollector()
        recorder.onSegmentFinalized = { collector.recordSegment($0) }
        recorder.onError = { collector.recordError($0) }

        let captureID = UUID()
        try recorder.start(captureID: captureID)
        backend.emitSineWave(sampleRate: 48_000, duration: 0.3, chunkFrames: 4800)

        recorder.handleInterruption(
            typeRawValue: AVAudioSession.InterruptionType.began.rawValue,
            optionsRawValue: 0
        )
        XCTAssertTrue(collector.waitForSegmentCount(1, timeout: 2.0))

        recorder.handleInterruption(
            typeRawValue: AVAudioSession.InterruptionType.ended.rawValue,
            optionsRawValue: AVAudioSession.InterruptionOptions.shouldResume.rawValue
        )
        XCTAssertTrue(collector.waitForErrorCount(1, timeout: 2.0))

        XCTAssertEqual(collector.errors, ["interrupted"])
        XCTAssertEqual(collector.segments.count, 1)
        XCTAssertNotNil(store.segmentData(captureID, index: 0))
        XCTAssertNil(store.segmentData(captureID, index: 1))
    }

    func testStopWhileInterruptedReturnsPreviouslySealedSegmentCount() throws {
        let backend = MockAudioCaptureBackend()
        let recorder = WatchSegmentedRecorder(
            store: store,
            segmentDuration: 10.0,
            backend: backend,
            observeSessionNotifications: false
        )
        let collector = RecorderEventCollector()
        recorder.onSegmentFinalized = { collector.recordSegment($0) }
        recorder.onError = { collector.recordError($0) }

        let captureID = UUID()
        try recorder.start(captureID: captureID)
        backend.emitSineWave(sampleRate: 48_000, duration: 0.3, chunkFrames: 4800)

        recorder.handleInterruption(
            typeRawValue: AVAudioSession.InterruptionType.began.rawValue,
            optionsRawValue: 0
        )
        XCTAssertTrue(collector.waitForSegmentCount(1, timeout: 2.0))

        let count = recorder.stop()
        XCTAssertEqual(count, 1)
        XCTAssertEqual(collector.segments.count, 1)
        XCTAssertTrue(collector.errors.isEmpty)
        XCTAssertNotNil(store.segmentData(captureID, index: 0))
    }

    // MARK: - RMS Metering, Empty-Tap Guard & 16 kHz PCM Feed

    func testNormalizedLevelMapsSilenceSpeechAndFullScaleAcrossPerceptualDB() {
        XCTAssertEqual(WatchSegmentedRecorder.normalizedLevel(fromRMS: 0), 0, accuracy: 0.0001)
        XCTAssertEqual(WatchSegmentedRecorder.normalizedLevel(fromRMS: 0.001), 0, accuracy: 0.0001)
        let speech = WatchSegmentedRecorder.normalizedLevel(fromRMS: 0.05) // ~-26 dB
        XCTAssertGreaterThan(speech, 0.45)
        XCTAssertLessThan(speech, 0.65)
        XCTAssertEqual(WatchSegmentedRecorder.normalizedLevel(fromRMS: 0.8), 1.0, accuracy: 0.0001)
    }

    func testAudioLevelMeterThrottlesAndAppliesAttackDecay() {
        var meter = WatchAudioLevelMeter()
        let first = meter.ingest(rawLevel: 0.8, at: 1.0)
        XCTAssertNotNil(first)
        XCTAssertEqual(first ?? 0, 0.52, accuracy: 0.01) // 0.65 attack from 0
        XCTAssertTrue(meter.hasDetectedSpeech)

        // Within 15 Hz window (0.02s later): throttled, returns nil.
        XCTAssertNil(meter.ingest(rawLevel: 0.9, at: 1.02))

        // After throttle interval with silence: decays smoothly rather than snapping to 0.
        let decayed = meter.ingest(rawLevel: 0.0, at: 1.10)
        XCTAssertNotNil(decayed)
        XCTAssertGreaterThan(decayed ?? 0, 0.3)
        XCTAssertLessThan(decayed ?? 1, 0.8)
    }

    func testRecorderEmitsAudioLevelsMetricsAnd16kSamples() throws {
        let backend = MockAudioCaptureBackend()
        let recorder = WatchSegmentedRecorder(
            store: store,
            segmentDuration: 10.0,
            minimumDuration: 0.35,
            backend: backend,
            observeSessionNotifications: false
        )
        let collector = RecorderEventCollector()
        recorder.onSegmentFinalized = { collector.recordSegment($0) }
        recorder.onAudioLevel = { collector.recordLevel($0) }
        recorder.onPCM16kSamples = { collector.recordPCMSamples($0.count) }

        let captureID = UUID()
        try recorder.start(captureID: captureID)
        backend.emitSineWave(sampleRate: 48_000, duration: 0.5, chunkFrames: 4800)

        let metrics = recorder.stopWithMetrics()

        XCTAssertEqual(metrics.segmentCount, 1)
        XCTAssertGreaterThanOrEqual(metrics.capturedDuration, 0.45)
        XCTAssertGreaterThan(metrics.peakAudioLevel, 0.5)
        XCTAssertTrue(metrics.hasDetectedSpeech)
        XCTAssertFalse(collector.levels.isEmpty)
        XCTAssertGreaterThan(collector.totalPCMSamples, 6000)
    }

    func testMinimumDurationGuardDiscardsUltraShortAccidentalTap() throws {
        let backend = MockAudioCaptureBackend()
        let recorder = WatchSegmentedRecorder(
            store: store,
            segmentDuration: 10.0,
            minimumDuration: 0.35,
            backend: backend,
            observeSessionNotifications: false
        )
        let collector = RecorderEventCollector()
        recorder.onSegmentFinalized = { collector.recordSegment($0) }

        let captureID = UUID()
        try recorder.start(captureID: captureID)
        backend.emitSineWave(sampleRate: 48_000, duration: 0.1, chunkFrames: 4800)

        let metrics = recorder.stopWithMetrics()

        XCTAssertEqual(metrics.segmentCount, 0)
        XCTAssertLessThan(metrics.capturedDuration, 0.35)
        XCTAssertTrue(collector.segments.isEmpty)
        XCTAssertNil(
            store.segmentData(captureID, index: 0),
            "ultra-short accidental tap should clean up its temporary segment file"
        )
    }

    func testRouteChangeRestartsBackendWithoutSplittingSegment() throws {
        let backend = MockAudioCaptureBackend()
        let recorder = WatchSegmentedRecorder(
            store: store,
            segmentDuration: 10.0,
            backend: backend,
            observeSessionNotifications: false
        )
        let collector = RecorderEventCollector()
        recorder.onSegmentFinalized = { collector.recordSegment($0) }
        recorder.onError = { collector.recordError($0) }

        let captureID = UUID()
        try recorder.start(captureID: captureID)
        backend.emitSineWave(sampleRate: 48_000, duration: 0.2, chunkFrames: 4800)

        recorder.handleRouteChange(
            reasonRawValue: AVAudioSession.RouteChangeReason.newDeviceAvailable.rawValue
        )
        XCTAssertTrue(backend.waitForRouteRestartCount(1, timeout: 2.0))

        // Hardware input changes to 16 kHz after Bluetooth route switch.
        backend.emitSineWave(sampleRate: 16_000, duration: 0.2, chunkFrames: 1600)
        let count = recorder.stop()

        XCTAssertEqual(count, 1)
        XCTAssertEqual(collector.segments.count, 1)
        XCTAssertTrue(collector.errors.isEmpty)
        XCTAssertNotNil(store.segmentData(captureID, index: 0))
    }

    func testMediaServicesResetSealsSegmentAndResumesIntoNextSegment() throws {
        let backend = MockAudioCaptureBackend()
        let recorder = WatchSegmentedRecorder(
            store: store,
            segmentDuration: 10.0,
            backend: backend,
            observeSessionNotifications: false
        )
        let collector = RecorderEventCollector()
        recorder.onSegmentFinalized = { collector.recordSegment($0) }
        recorder.onError = { collector.recordError($0) }

        let captureID = UUID()
        try recorder.start(captureID: captureID)
        backend.emitSineWave(sampleRate: 48_000, duration: 0.2, chunkFrames: 4800)

        recorder.handleMediaServicesReset()
        XCTAssertTrue(collector.waitForSegmentCount(1, timeout: 2.0))
        XCTAssertTrue(backend.waitForResetRestartCount(1, timeout: 2.0))

        backend.emitSineWave(sampleRate: 48_000, duration: 0.2, chunkFrames: 4800)
        let count = recorder.stop()

        XCTAssertEqual(count, 2)
        XCTAssertEqual(collector.segments.map(\.index), [0, 1])
        XCTAssertTrue(collector.errors.isEmpty)
    }
}

// MARK: - Test Doubles

private final class MockAudioCaptureBackend: WatchAudioCaptureBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var _isRunning = false
    private var bufferHandler: (@Sendable (AVAudioPCMBuffer) -> Void)?

    private(set) var startCount = 0
    private(set) var pauseCount = 0
    private(set) var resumeCount = 0
    private(set) var routeRestartCount = 0
    private(set) var resetRestartCount = 0
    private(set) var stopCount = 0

    var failOnResume = false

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
        startCount += 1
        _isRunning = true
        bufferHandler = onBuffer
        lock.unlock()
    }

    func restartAfterRouteChange(
        tapBufferSize: AVAudioFrameCount,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void
    ) throws {
        lock.lock()
        routeRestartCount += 1
        _isRunning = true
        bufferHandler = onBuffer
        lock.unlock()
    }

    func pauseForInterruption() {
        lock.lock()
        pauseCount += 1
        _isRunning = false
        bufferHandler = nil
        lock.unlock()
    }

    func resumeAfterInterruption(
        tapBufferSize: AVAudioFrameCount,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void
    ) throws {
        lock.lock()
        let shouldFail = failOnResume
        lock.unlock()
        if shouldFail {
            throw WatchRecorderError.invalidInputFormat
        }
        lock.lock()
        resumeCount += 1
        _isRunning = true
        bufferHandler = onBuffer
        lock.unlock()
    }

    func resetAndRestartAfterMediaServicesReset(
        tapBufferSize: AVAudioFrameCount,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void
    ) throws {
        lock.lock()
        resetRestartCount += 1
        _isRunning = true
        bufferHandler = onBuffer
        lock.unlock()
    }

    func stopAndDeactivate() {
        lock.lock()
        stopCount += 1
        _isRunning = false
        bufferHandler = nil
        lock.unlock()
    }

    func emitSineWave(sampleRate: Double, duration: TimeInterval, chunkFrames: AVAudioFrameCount) {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        ) else { return }

        let totalFrames = Int(sampleRate * duration)
        var emitted = 0
        while emitted < totalFrames {
            let count = min(Int(chunkFrames), totalFrames - emitted)
            guard let buffer = AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: AVAudioFrameCount(count)
            ) else { break }
            buffer.frameLength = AVAudioFrameCount(count)
            if let channel = buffer.floatChannelData?[0] {
                for frame in 0..<count {
                    let t = Double(emitted + frame) / sampleRate
                    channel[frame] = Float(sin(2.0 * Double.pi * 440.0 * t) * 0.25)
                }
            }
            lock.lock()
            let handler = bufferHandler
            lock.unlock()
            handler?(buffer)
            emitted += count
        }
    }

    func waitForRouteRestartCount(_ expected: Int, timeout: TimeInterval) -> Bool {
        waitUntil(timeout: timeout) {
            self.lock.lock()
            defer { self.lock.unlock() }
            return self.routeRestartCount >= expected
        }
    }

    func waitForResetRestartCount(_ expected: Int, timeout: TimeInterval) -> Bool {
        waitUntil(timeout: timeout) {
            self.lock.lock()
            defer { self.lock.unlock() }
            return self.resetRestartCount >= expected
        }
    }

    private func waitUntil(timeout: TimeInterval, predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return predicate()
    }
}

private final class RecorderEventCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var _segments: [WatchAudioSegmentDescriptor] = []
    private var _errors: [String] = []
    private var _interruptions: [Bool] = []
    private var _levels: [Double] = []
    private var _totalPCMSamples = 0

    var segments: [WatchAudioSegmentDescriptor] {
        lock.lock()
        defer { lock.unlock() }
        return _segments
    }

    var errors: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _errors
    }

    var levels: [Double] {
        lock.lock()
        defer { lock.unlock() }
        return _levels
    }

    var totalPCMSamples: Int {
        lock.lock()
        defer { lock.unlock() }
        return _totalPCMSamples
    }

    func recordSegment(_ descriptor: WatchAudioSegmentDescriptor) {
        lock.lock()
        _segments.append(descriptor)
        lock.unlock()
    }

    func recordError(_ error: String) {
        lock.lock()
        _errors.append(error)
        lock.unlock()
    }

    func recordInterruption(_ interrupted: Bool) {
        lock.lock()
        _interruptions.append(interrupted)
        lock.unlock()
    }

    func recordLevel(_ level: Double) {
        lock.lock()
        _levels.append(level)
        lock.unlock()
    }

    func recordPCMSamples(_ count: Int) {
        lock.lock()
        _totalPCMSamples += count
        lock.unlock()
    }

    func waitForSegmentCount(_ expected: Int, timeout: TimeInterval) -> Bool {
        waitUntil(timeout: timeout) { self.segments.count >= expected }
    }

    func waitForErrorCount(_ expected: Int, timeout: TimeInterval) -> Bool {
        waitUntil(timeout: timeout) { self.errors.count >= expected }
    }

    func waitForInterruptionResume(timeout: TimeInterval) -> Bool {
        waitUntil(timeout: timeout) {
            self.lock.lock()
            defer { self.lock.unlock() }
            return self._interruptions.last == false && self._interruptions.contains(true)
        }
    }

    private func waitUntil(timeout: TimeInterval, predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return predicate()
    }
}
