import AVFoundation
import Foundation
import WatchShared

/// Injectable audio-engine seam so `WatchSegmentedRecorder` uses real
/// `AVAudioEngine` + `AVAudioSession` in production while unit tests can drive
/// deterministic synthetic PCM buffers and interruption/route-change events
/// through the exact same AAC `.m4a` encoding, rotation, metering, and hashing
/// pipeline.
protocol WatchAudioCaptureBackend: AnyObject, Sendable {
    var isRunning: Bool { get }

    func configureAndStart(
        tapBufferSize: AVAudioFrameCount,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void
    ) throws

    func restartAfterRouteChange(
        tapBufferSize: AVAudioFrameCount,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void
    ) throws

    func pauseForInterruption()

    func resumeAfterInterruption(
        tapBufferSize: AVAudioFrameCount,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void
    ) throws

    func resetAndRestartAfterMediaServicesReset(
        tapBufferSize: AVAudioFrameCount,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void
    ) throws

    func stopAndDeactivate()
}

enum WatchRecorderError: LocalizedError {
    case invalidInputFormat
    case converterCreationFailed

    var errorDescription: String? {
        switch self {
        case .invalidInputFormat:
            "Audio input format has zero sample rate or channel count."
        case .converterCreationFailed:
            "Unable to create audio format converter for AAC segment output."
        }
    }
}

/// Smooth attack/decay + ~15 Hz throttle for real-time Watch waveform levels.
struct WatchAudioLevelMeter: Sendable {
    static let minimumEmitInterval: TimeInterval = 1.0 / 15.0
    static let speechThreshold: Double = 0.08

    private(set) var smoothedLevel: Double = 0
    private(set) var peakLevel: Double = 0
    private var lastEmitTime: TimeInterval = -.greatestFiniteMagnitude

    var hasDetectedSpeech: Bool {
        peakLevel >= Self.speechThreshold
    }

    mutating func reset() {
        smoothedLevel = 0
        peakLevel = 0
        lastEmitTime = -.greatestFiniteMagnitude
    }

    /// Updates smoothed attack/decay level and returns a value to publish if
    /// the throttle interval has elapsed (or this is the initial sample).
    mutating func ingest(rawLevel: Double, at now: TimeInterval) -> Double? {
        let clamped = min(1.0, max(0.0, rawLevel.isFinite ? rawLevel : 0.0))
        if clamped > peakLevel {
            peakLevel = clamped
        }
        let coefficient = clamped > smoothedLevel ? 0.65 : 0.28
        smoothedLevel = smoothedLevel + (clamped - smoothedLevel) * coefficient
        if smoothedLevel < 0.005 {
            smoothedLevel = 0
        }

        if now - lastEmitTime >= Self.minimumEmitInterval {
            lastEmitTime = now
            return smoothedLevel
        }
        return nil
    }
}

/// Production `AVAudioEngine` backend. Configures `.record` once in the
/// foreground and keeps a single continuous input tap running across 5-minute
/// segment rotations so audio I/O never stops and `AVAudioSession` never
/// deactivates while the wrist is down.
final class LiveAVAudioEngineBackend: WatchAudioCaptureBackend, @unchecked Sendable {
    private var engine = AVAudioEngine()
    private var hasTapInstalled = false

    var isRunning: Bool {
        engine.isRunning
    }

    func configureAndStart(
        tapBufferSize: AVAudioFrameCount,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void
    ) throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .default)
        try session.setActive(true)
        try installTapAndStartEngine(tapBufferSize: tapBufferSize, onBuffer: onBuffer)
    }

    func restartAfterRouteChange(
        tapBufferSize: AVAudioFrameCount,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void
    ) throws {
        removeTapAndStopEngine(reset: true)
        try installTapAndStartEngine(tapBufferSize: tapBufferSize, onBuffer: onBuffer)
    }

    func pauseForInterruption() {
        // Keep AVAudioSession ownership untouched while interrupted.
        removeTapAndStopEngine(reset: false)
    }

    func resumeAfterInterruption(
        tapBufferSize: AVAudioFrameCount,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void
    ) throws {
        removeTapAndStopEngine(reset: true)
        engine = AVAudioEngine()
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .default)
        try session.setActive(true)
        try installTapAndStartEngine(tapBufferSize: tapBufferSize, onBuffer: onBuffer)
    }

    func resetAndRestartAfterMediaServicesReset(
        tapBufferSize: AVAudioFrameCount,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void
    ) throws {
        hasTapInstalled = false
        engine = AVAudioEngine()
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .default)
        try session.setActive(true)
        try installTapAndStartEngine(tapBufferSize: tapBufferSize, onBuffer: onBuffer)
    }

    func stopAndDeactivate() {
        removeTapAndStopEngine(reset: true)
        try? AVAudioSession.sharedInstance().setActive(
            false,
            options: .notifyOthersOnDeactivation
        )
    }

    // MARK: - Internals

    private func installTapAndStartEngine(
        tapBufferSize: AVAudioFrameCount,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void
    ) throws {
        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw WatchRecorderError.invalidInputFormat
        }
        if hasTapInstalled {
            inputNode.removeTap(onBus: 0)
            hasTapInstalled = false
        }
        inputNode.installTap(onBus: 0, bufferSize: tapBufferSize, format: format) { buffer, _ in
            onBuffer(buffer)
        }
        hasTapInstalled = true
        engine.prepare()
        do {
            try engine.start()
        } catch {
            removeTapAndStopEngine(reset: true)
            throw error
        }
    }

    private func removeTapAndStopEngine(reset: Bool) {
        if hasTapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            hasTapInstalled = false
        }
        engine.stop()
        if reset {
            engine.reset()
        }
    }
}

/// Records durable, ordered AAC `.m4a` segments on the Watch using a single
/// continuous `AVAudioEngine` input tap writing to a swappable `AVAudioFile`
/// on a dedicated serial write queue.
///
/// - Requested format: mono AAC-LC `.m4a`, 16 kHz, 32 kbps. The actual
///   negotiated format is read back from each `AVAudioFile` and persisted in
///   its `WatchAudioSegmentDescriptor`.
/// - Seamless rotation: every `segmentDuration` seconds of written audio, the
///   current `AVAudioFile` is flushed/closed, hashed (SHA-256 + byte count),
///   and handed off while the next segment opens immediately on the write queue
///   — audio I/O never stops and `AVAudioSession` never deactivates while the
///   wrist is down.
/// - Real-time metering: computes normalized RMS audio levels (`0.0...1.0`,
///   perceptual `-50 dB ... -6 dB` mapping) inside the audio tap with zero
///   heap allocations, throttled at ~15 Hz to drive `MuesliWatchWaveformView`.
/// - Interruption recovery: observes `AVAudioSession` interruption, route
///   change, and media-services-reset notifications so calls/Siri seal the
///   in-progress segment durably with zero audio loss and resume into the next
///   segment index when `.shouldResume` is signaled.
final class WatchSegmentedRecorder: @unchecked Sendable {
    static let requestedSampleRate: Double = 16_000
    static let requestedBitRate = 32_000
    static let requestedChannels = 1
    static let defaultTapBufferSize: AVAudioFrameCount = 4096

    struct CaptureMetrics: Equatable, Sendable {
        let segmentCount: Int
        let capturedDuration: TimeInterval
        let peakAudioLevel: Double
        let hasDetectedSpeech: Bool
    }

    private struct ActiveSegment {
        let index: Int
        let url: URL
        var file: AVAudioFile?
        let negotiatedFormat: WatchAudioFormat
        var framesWritten: AVAudioFramePosition = 0
        var durationWritten: TimeInterval = 0
    }

    private struct UncheckedPCMBuffer: @unchecked Sendable {
        let buffer: AVAudioPCMBuffer
    }

    private final class OneShotSupplyFlag: @unchecked Sendable {
        var supplied = false
    }

    private let writeQueue = DispatchQueue(
        label: "com.phequals7.muesli.watch.recorder.write",
        qos: .userInitiated
    )
    private let meterLock = NSLock()
    private var levelMeter = WatchAudioLevelMeter()

    private let store: WatchCaptureStore
    private let segmentDuration: TimeInterval
    private let minimumDuration: TimeInterval
    private let backend: any WatchAudioCaptureBackend
    private let observeSessionNotifications: Bool

    // All mutable recording state below is strictly confined to `writeQueue`.
    private var captureID: UUID?
    private var activeSegment: ActiveSegment?
    private var nextSegmentIndex = 0
    private var finalizedSegmentCount = 0
    private var totalDurationWritten: TimeInterval = 0
    private var isInterrupted = false
    private var isStopping = false
    private var converter: AVAudioConverter?
    private var converterInputFormat: AVAudioFormat?
    private var converterOutputFormat: AVAudioFormat?
    private var notificationTokens: [NSObjectProtocol] = []

    /// Fired on `writeQueue` after a segment is closed and durable on disk.
    var onSegmentFinalized: (@Sendable (WatchAudioSegmentDescriptor) -> Void)?
    /// Fired when a fatal or unrecoverable interruption ends recording.
    var onError: (@Sendable (String) -> Void)?
    /// Fired when an audio session interruption begins (`true`) or resumes (`false`).
    var onInterruptionChanged: (@Sendable (Bool) -> Void)?
    /// Fired at ~15 Hz with smoothed normalized mic energy (`0.0...1.0`).
    var onAudioLevel: (@Sendable (Double) -> Void)?
    /// Optional 16 kHz mono Float32 PCM stream for on-Watch ASR (e.g. TinyASR).
    var onPCM16kSamples: (@Sendable ([Float]) -> Void)?

    init(
        store: WatchCaptureStore,
        segmentDuration: TimeInterval = 300,
        minimumDuration: TimeInterval = 0,
        backend: any WatchAudioCaptureBackend = LiveAVAudioEngineBackend(),
        observeSessionNotifications: Bool = true
    ) {
        self.store = store
        self.segmentDuration = max(0.05, segmentDuration)
        self.minimumDuration = max(0, minimumDuration)
        self.backend = backend
        self.observeSessionNotifications = observeSessionNotifications
    }

    deinit {
        let tokens = notificationTokens
        for token in tokens {
            NotificationCenter.default.removeObserver(token)
        }
    }

    var isRecording: Bool {
        writeQueue.sync {
            captureID != nil && !isStopping && (backend.isRunning || isInterrupted)
        }
    }

    var currentTime: TimeInterval {
        writeQueue.sync { totalDurationWritten }
    }

    var capturedDuration: TimeInterval {
        writeQueue.sync { totalDurationWritten }
    }

    var peakAudioLevel: Double {
        meterLock.lock()
        defer { meterLock.unlock() }
        return levelMeter.peakLevel
    }

    var hasDetectedSpeech: Bool {
        meterLock.lock()
        defer { meterLock.unlock() }
        return levelMeter.hasDetectedSpeech
    }

    /// Starts continuous recording at segment 0 for `captureID`. Must be
    /// called in the foreground after microphone permission is granted.
    func start(captureID: UUID) throws {
        try writeQueue.sync {
            guard self.captureID == nil else { return }
            self.captureID = captureID
            self.nextSegmentIndex = 0
            self.finalizedSegmentCount = 0
            self.totalDurationWritten = 0
            self.isInterrupted = false
            self.isStopping = false
            self.converter = nil
            self.converterInputFormat = nil
            self.converterOutputFormat = nil

            meterLock.lock()
            levelMeter.reset()
            meterLock.unlock()

            do {
                self.activeSegment = try openSegmentLocked(captureID: captureID, index: 0)
                if observeSessionNotifications {
                    registerNotificationsLocked()
                }
                try backend.configureAndStart(
                    tapBufferSize: Self.defaultTapBufferSize,
                    onBuffer: makeTapHandler()
                )
            } catch {
                removeNotificationsLocked()
                closeAndDiscardActiveSegmentLocked()
                backend.stopAndDeactivate()
                self.captureID = nil
                throw error
            }
        }
    }

    /// Stops recording and returns the exact count of finalized segments.
    @discardableResult
    func stop() -> Int {
        stopWithMetrics().segmentCount
    }

    /// Stops recording, drains any already-queued tap buffers into the active
    /// segment, finalizes it durably as the final segment (unless discarded as
    /// shorter than `minimumDuration`), and deactivates the audio session.
    @discardableResult
    func stopWithMetrics() -> CaptureMetrics {
        // Phase 1: stop the audio tap so no further buffers can enqueue.
        let shouldFinalize: Bool = writeQueue.sync {
            guard captureID != nil, !isStopping else { return false }
            isStopping = true
            removeNotificationsLocked()
            backend.stopAndDeactivate()
            return true
        }
        guard shouldFinalize else {
            return CaptureMetrics(
                segmentCount: 0,
                capturedDuration: 0,
                peakAudioLevel: 0,
                hasDetectedSpeech: false
            )
        }

        // Phase 2: drain any tap buffers that were already queued onto
        // `writeQueue` right before the tap stopped, then seal the active
        // segment and return exact metrics.
        return writeQueue.sync {
            let duration = totalDurationWritten
            let isBelowMinimumDuration =
                finalizedSegmentCount == 0 && minimumDuration > 0 && duration < minimumDuration
            if isBelowMinimumDuration {
                closeAndDiscardActiveSegmentLocked()
            } else {
                finalizeActiveSegmentLocked(isFinal: true)
            }
            let totalSegments = finalizedSegmentCount
            meterLock.lock()
            let peak = levelMeter.peakLevel
            let detectedSpeech = levelMeter.hasDetectedSpeech
            meterLock.unlock()

            resetStateLocked()
            return CaptureMetrics(
                segmentCount: totalSegments,
                capturedDuration: duration,
                peakAudioLevel: peak,
                hasDetectedSpeech: detectedSpeech
            )
        }
    }

    // MARK: - RMS Audio Level Mapping (zero allocations)

    /// Computes normalized RMS energy (`0.0...1.0`) from an `AVAudioPCMBuffer`
    /// with zero heap allocations, mapped across `-50 dB ... -6 dB`.
    static func normalizedLevel(from buffer: AVAudioPCMBuffer) -> Double {
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else { return 0 }

        let stride = buffer.format.isInterleaved ? max(1, Int(buffer.format.channelCount)) : 1
        var sumSquares = 0.0

        if let channel = buffer.floatChannelData?[0] {
            var idx = 0
            for _ in 0..<frameCount {
                let sample = Double(channel[idx])
                sumSquares += sample * sample
                idx += stride
            }
        } else if let channel = buffer.int16ChannelData?[0] {
            let invScale = 1.0 / Double(Int16.max)
            var idx = 0
            for _ in 0..<frameCount {
                let sample = Double(channel[idx]) * invScale
                sumSquares += sample * sample
                idx += stride
            }
        } else if let channel = buffer.int32ChannelData?[0] {
            let invScale = 1.0 / Double(Int32.max)
            var idx = 0
            for _ in 0..<frameCount {
                let sample = Double(channel[idx]) * invScale
                sumSquares += sample * sample
                idx += stride
            }
        } else {
            return 0
        }

        let rms = sqrt(sumSquares / Double(frameCount))
        return normalizedLevel(fromRMS: rms)
    }

    static func normalizedLevel(fromRMS rms: Double) -> Double {
        guard rms.isFinite, rms > 0 else { return 0 }
        let db = 20.0 * log10(max(rms, 1e-6))
        let minDB = -50.0
        let maxDB = -6.0
        let linear = (db - minDB) / (maxDB - minDB)
        return min(1.0, max(0.0, linear))
    }

    // MARK: - Audio Session Notifications (also callable directly by unit tests)

    func handleInterruption(typeRawValue: UInt, optionsRawValue: UInt) {
        writeQueue.async { [weak self] in
            guard let self, let captureID = self.captureID, !self.isStopping else { return }
            guard let type = AVAudioSession.InterruptionType(rawValue: typeRawValue) else { return }
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsRawValue)

            switch type {
            case .began:
                guard !self.isInterrupted else { return }
                self.isInterrupted = true
                self.backend.pauseForInterruption()
                // Durably seal whatever audio was captured before the interruption.
                if self.finalizeActiveSegmentLocked(isFinal: false) {
                    self.nextSegmentIndex += 1
                }
                self.onInterruptionChanged?(true)

            case .ended:
                guard self.isInterrupted else { return }
                guard options.contains(.shouldResume) else {
                    self.tearDownAfterUnrecoverableErrorLocked(reason: "interrupted")
                    return
                }
                do {
                    self.activeSegment = try self.openSegmentLocked(
                        captureID: captureID,
                        index: self.nextSegmentIndex
                    )
                    self.converter = nil
                    self.converterInputFormat = nil
                    self.converterOutputFormat = nil
                    try self.backend.resumeAfterInterruption(
                        tapBufferSize: Self.defaultTapBufferSize,
                        onBuffer: self.makeTapHandler()
                    )
                    self.isInterrupted = false
                    self.onInterruptionChanged?(false)
                } catch {
                    NSLog("[WatchSegmentedRecorder] failed to resume after interruption: \(error)")
                    self.closeAndDiscardActiveSegmentLocked()
                    self.tearDownAfterUnrecoverableErrorLocked(reason: "interrupted")
                }

            @unknown default:
                break
            }
        }
    }

    func handleRouteChange(reasonRawValue: UInt) {
        writeQueue.async { [weak self] in
            guard let self, self.captureID != nil, !self.isStopping, !self.isInterrupted else {
                return
            }
            guard let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRawValue) else {
                return
            }
            switch reason {
            case .oldDeviceUnavailable, .newDeviceAvailable, .categoryChange,
                 .override, .routeConfigurationChange:
                do {
                    self.converter = nil
                    self.converterInputFormat = nil
                    self.converterOutputFormat = nil
                    try self.backend.restartAfterRouteChange(
                        tapBufferSize: Self.defaultTapBufferSize,
                        onBuffer: self.makeTapHandler()
                    )
                } catch {
                    NSLog("[WatchSegmentedRecorder] route change recovery failed: \(error)")
                    self.finalizeActiveSegmentLocked(isFinal: true)
                    self.tearDownAfterUnrecoverableErrorLocked(reason: "routeChangeFailed")
                }
            default:
                break
            }
        }
    }

    func handleMediaServicesReset() {
        writeQueue.async { [weak self] in
            guard let self, let captureID = self.captureID, !self.isStopping else { return }
            if self.finalizeActiveSegmentLocked(isFinal: false) {
                self.nextSegmentIndex += 1
            }
            self.converter = nil
            self.converterInputFormat = nil
            self.converterOutputFormat = nil
            do {
                self.activeSegment = try self.openSegmentLocked(
                    captureID: captureID,
                    index: self.nextSegmentIndex
                )
                try self.backend.resetAndRestartAfterMediaServicesReset(
                    tapBufferSize: Self.defaultTapBufferSize,
                    onBuffer: self.makeTapHandler()
                )
                self.isInterrupted = false
                self.onInterruptionChanged?(false)
            } catch {
                NSLog("[WatchSegmentedRecorder] media services reset recovery failed: \(error)")
                self.closeAndDiscardActiveSegmentLocked()
                self.tearDownAfterUnrecoverableErrorLocked(reason: "mediaServicesReset")
            }
        }
    }

    // MARK: - Tap & Buffer Pipeline

    private func makeTapHandler() -> @Sendable (AVAudioPCMBuffer) -> Void {
        { [weak self] buffer in
            guard let self else { return }
            // Compute RMS mic level right on the tap thread with zero heap
            // allocations and throttle emissions to ~15 Hz.
            let rawLevel = Self.normalizedLevel(from: buffer)
            let now = CFAbsoluteTimeGetCurrent()
            self.meterLock.lock()
            let emitted = self.levelMeter.ingest(rawLevel: rawLevel, at: now)
            self.meterLock.unlock()
            if let emitted {
                self.onAudioLevel?(emitted)
            }

            // Copy immediately on the audio tap thread because AVAudioEngine
            // reuses the underlying buffer once this callback returns.
            guard let copy = Self.copyBuffer(buffer) else { return }
            let boxed = UncheckedPCMBuffer(buffer: copy)
            self.writeQueue.async { [weak self] in
                self?.processBufferLocked(boxed.buffer)
            }
        }
    }

    private func processBufferLocked(_ buffer: AVAudioPCMBuffer) {
        guard let captureID, !isInterrupted, buffer.frameLength > 0 else { return }

        if activeSegment == nil {
            do {
                activeSegment = try openSegmentLocked(
                    captureID: captureID,
                    index: nextSegmentIndex
                )
            } catch {
                NSLog("[WatchSegmentedRecorder] failed to lazily open segment: \(error)")
                tearDownAfterUnrecoverableErrorLocked(reason: "encodeError")
                return
            }
        }

        guard var segment = activeSegment, let file = segment.file else { return }

        do {
            let writtenFrames = try writePCMBufferLocked(buffer, to: file)
            if writtenFrames > 0 {
                let sampleRate = file.processingFormat.sampleRate
                let deltaDuration = sampleRate > 0 ? Double(writtenFrames) / sampleRate : 0
                segment.framesWritten += writtenFrames
                segment.durationWritten += deltaDuration
                totalDurationWritten += deltaDuration
                activeSegment = segment

                // Seamlessly rotate without stopping the engine or session.
                if !isStopping, segment.durationWritten >= segmentDuration {
                    rotateSegmentLocked()
                }
            }
        } catch {
            NSLog("[WatchSegmentedRecorder] AAC write failed: \(error)")
            finalizeActiveSegmentLocked(isFinal: true)
            tearDownAfterUnrecoverableErrorLocked(reason: "encodeError")
        }
    }

    private func writePCMBufferLocked(
        _ buffer: AVAudioPCMBuffer,
        to file: AVAudioFile
    ) throws -> AVAudioFramePosition {
        let targetFormat = file.processingFormat
        if buffer.format.isEqual(targetFormat) {
            try file.write(from: buffer)
            forwardPCM16kIfNeeded(buffer)
            return AVAudioFramePosition(buffer.frameLength)
        }

        let audioConverter: AVAudioConverter
        if let existing = converter,
           converterInputFormat?.isEqual(buffer.format) == true,
           converterOutputFormat?.isEqual(targetFormat) == true
        {
            audioConverter = existing
        } else {
            guard let created = AVAudioConverter(from: buffer.format, to: targetFormat) else {
                throw WatchRecorderError.converterCreationFailed
            }
            converter = created
            converterInputFormat = buffer.format
            converterOutputFormat = targetFormat
            audioConverter = created
        }

        let ratio = targetFormat.sampleRate / buffer.format.sampleRate
        let outputCapacity = max(
            AVAudioFrameCount(1),
            AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 64
        )
        guard let outputBuffer = AVAudioPCMBuffer(
            pcmFormat: targetFormat,
            frameCapacity: outputCapacity
        ) else {
            throw WatchRecorderError.converterCreationFailed
        }

        let supplyFlag = OneShotSupplyFlag()
        var convertError: NSError?
        let status = audioConverter.convert(to: outputBuffer, error: &convertError) { _, outStatus in
            if supplyFlag.supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplyFlag.supplied = true
            outStatus.pointee = .haveData
            return buffer
        }
        if status == .error, let convertError {
            throw convertError
        }
        guard outputBuffer.frameLength > 0 else { return 0 }
        try file.write(from: outputBuffer)
        forwardPCM16kIfNeeded(outputBuffer)
        return AVAudioFramePosition(outputBuffer.frameLength)
    }

    private func forwardPCM16kIfNeeded(_ buffer: AVAudioPCMBuffer) {
        guard let onPCM16kSamples,
              let channel = buffer.floatChannelData?[0],
              buffer.frameLength > 0
        else { return }
        let samples = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        onPCM16kSamples(samples)
    }

    // MARK: - Segment File Management (writeQueue-confined)

    private var aacSettings: [String: Any] {
        [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: Self.requestedSampleRate,
            AVNumberOfChannelsKey: Self.requestedChannels,
            AVEncoderBitRateKey: Self.requestedBitRate
        ]
    }

    private func openSegmentLocked(captureID: UUID, index: Int) throws -> ActiveSegment {
        try store.createCaptureDirectory(captureID)
        let url = store.segmentFileURL(captureID, index: index)
        try? FileManager.default.removeItem(at: url)

        let file = try AVAudioFile(
            forWriting: url,
            settings: aacSettings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        store.applyProtection(to: url)

        let fileFormat = file.fileFormat
        let negotiatedRate = fileFormat.sampleRate > 0
            ? fileFormat.sampleRate
            : file.processingFormat.sampleRate
        let negotiatedChannels = fileFormat.channelCount > 0
            ? Int(fileFormat.channelCount)
            : Int(file.processingFormat.channelCount)
        let negotiatedBitRate = (fileFormat.settings[AVEncoderBitRateKey] as? Int)
            ?? Self.requestedBitRate

        let negotiated = WatchAudioFormat(
            container: "m4a",
            codec: "aac-lc",
            sampleRateHz: negotiatedRate,
            channelCount: negotiatedChannels,
            bitRatebps: negotiatedBitRate
        )
        return ActiveSegment(
            index: index,
            url: url,
            file: file,
            negotiatedFormat: negotiated
        )
    }

    private func rotateSegmentLocked() {
        guard let captureID else { return }
        if finalizeActiveSegmentLocked(isFinal: false) {
            nextSegmentIndex += 1
        }
        do {
            activeSegment = try openSegmentLocked(captureID: captureID, index: nextSegmentIndex)
        } catch {
            NSLog("[WatchSegmentedRecorder] failed to open rotated segment \(nextSegmentIndex): \(error)")
            tearDownAfterUnrecoverableErrorLocked(reason: "rotationFailed")
        }
    }

    /// Closes the current `AVAudioFile` (flushing the `.m4a` container),
    /// computes SHA-256 + byte count, increments `finalizedSegmentCount`, and
    /// emits its descriptor. Returns `true` iff a non-empty segment was sealed.
    @discardableResult
    private func finalizeActiveSegmentLocked(isFinal: Bool) -> Bool {
        guard let captureID, var segment = activeSegment else { return false }
        activeSegment = nil

        if let file = segment.file {
            if #available(watchOS 11.0, *) {
                file.close()
            }
        }
        segment.file = nil

        guard segment.framesWritten > 0 else {
            try? FileManager.default.removeItem(at: segment.url)
            return false
        }

        store.applyProtection(to: segment.url)
        guard let data = try? Data(contentsOf: segment.url), !data.isEmpty else {
            onError?("segmentUnavailable")
            return false
        }

        let descriptor = WatchAudioSegmentDescriptor(
            captureID: captureID,
            index: segment.index,
            byteCount: data.count,
            sha256Hex: WatchIntegrity.sha256Hex(data),
            format: segment.negotiatedFormat,
            isFinal: isFinal
        )
        finalizedSegmentCount += 1
        onSegmentFinalized?(descriptor)
        return true
    }

    private func closeAndDiscardActiveSegmentLocked() {
        guard var segment = activeSegment else { return }
        activeSegment = nil
        if let file = segment.file {
            if #available(watchOS 11.0, *) {
                file.close()
            }
        }
        segment.file = nil
        try? FileManager.default.removeItem(at: segment.url)
    }

    private func tearDownAfterUnrecoverableErrorLocked(reason: String) {
        removeNotificationsLocked()
        backend.stopAndDeactivate()
        resetStateLocked()
        onInterruptionChanged?(false)
        onError?(reason)
    }

    private func resetStateLocked() {
        captureID = nil
        activeSegment = nil
        nextSegmentIndex = 0
        finalizedSegmentCount = 0
        totalDurationWritten = 0
        isInterrupted = false
        isStopping = false
        converter = nil
        converterInputFormat = nil
        converterOutputFormat = nil
    }

    // MARK: - Notification Registration (writeQueue-confined)

    private func registerNotificationsLocked() {
        removeNotificationsLocked()
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()

        let interruptionToken = center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: session,
            queue: nil
        ) { [weak self] notification in
            guard
                let typeRaw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            else { return }
            let optionsRaw = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            self?.handleInterruption(typeRawValue: typeRaw, optionsRawValue: optionsRaw)
        }

        let routeToken = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: session,
            queue: nil
        ) { [weak self] notification in
            guard
                let reasonRaw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            else { return }
            self?.handleRouteChange(reasonRawValue: reasonRaw)
        }

        let resetToken = center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: session,
            queue: nil
        ) { [weak self] _ in
            self?.handleMediaServicesReset()
        }

        notificationTokens = [interruptionToken, routeToken, resetToken]
    }

    private func removeNotificationsLocked() {
        let center = NotificationCenter.default
        for token in notificationTokens {
            center.removeObserver(token)
        }
        notificationTokens.removeAll()
    }

    // MARK: - PCM Buffer Copy

    private static func copyBuffer(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard
            buffer.frameLength > 0,
            let copy = AVAudioPCMBuffer(
                pcmFormat: buffer.format,
                frameCapacity: buffer.frameLength
            )
        else { return nil }
        copy.frameLength = buffer.frameLength
        let channels = Int(buffer.format.channelCount)
        let frames = Int(buffer.frameLength)

        if let src = buffer.floatChannelData, let dst = copy.floatChannelData {
            if buffer.format.isInterleaved {
                memcpy(dst[0], src[0], frames * channels * MemoryLayout<Float>.size)
            } else {
                for ch in 0..<channels {
                    memcpy(dst[ch], src[ch], frames * MemoryLayout<Float>.size)
                }
            }
            return copy
        }
        if let src = buffer.int16ChannelData, let dst = copy.int16ChannelData {
            if buffer.format.isInterleaved {
                memcpy(dst[0], src[0], frames * channels * MemoryLayout<Int16>.size)
            } else {
                for ch in 0..<channels {
                    memcpy(dst[ch], src[ch], frames * MemoryLayout<Int16>.size)
                }
            }
            return copy
        }
        if let src = buffer.int32ChannelData, let dst = copy.int32ChannelData {
            if buffer.format.isInterleaved {
                memcpy(dst[0], src[0], frames * channels * MemoryLayout<Int32>.size)
            } else {
                for ch in 0..<channels {
                    memcpy(dst[ch], src[ch], frames * MemoryLayout<Int32>.size)
                }
            }
            return copy
        }
        return nil
    }
}
