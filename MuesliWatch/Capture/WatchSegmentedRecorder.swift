import AVFoundation
import Foundation
import WatchShared

/// Records durable, ordered AAC segments on the Watch.
///
/// - Requested format: mono AAC-LC `.m4a`, 16 kHz, 32 kbps. The actual
///   negotiated format is read back from the recorder and persisted in each
///   descriptor.
/// - Rotation: every `segmentDuration` seconds the current file is closed,
///   hashed (SHA-256 + byte count), described, and handed off; recording
///   continues immediately into the next segment.
/// - Recording starts in the foreground and relies on watchOS's normal
///   audio-recording background behavior — no extended-runtime session
///   (Apple restricts those to declared self-care/mindfulness/alarm uses).
final class WatchSegmentedRecorder: NSObject, @unchecked Sendable {
    static let requestedSampleRate: Double = 16_000
    static let requestedBitRate = 32_000
    static let requestedChannels = 1

    private let queue = DispatchQueue(label: "com.phequals7.muesli.watch.recorder")
    private let store: WatchCaptureStore
    private let segmentDuration: TimeInterval

    private var recorder: AVAudioRecorder?
    private var rotationTimer: DispatchSourceTimer?
    private var captureID: UUID?
    private var nextSegmentIndex = 0

    /// Fired on a background queue after a segment is durable on disk.
    var onSegmentFinalized: (@Sendable (WatchAudioSegmentDescriptor) -> Void)?
    var onError: (@Sendable (String) -> Void)?

    init(store: WatchCaptureStore, segmentDuration: TimeInterval = 300) {
        self.store = store
        self.segmentDuration = segmentDuration
        super.init()
    }

    var isRecording: Bool {
        queue.sync { recorder?.isRecording ?? false }
    }

    var currentTime: TimeInterval {
        queue.sync { recorder?.currentTime ?? 0 }
    }

    /// Starts recording segment 0 for the capture. Must be called after
    /// microphone permission is granted.
    func start(captureID: UUID) throws {
        try queue.sync {
            guard self.captureID == nil else { return }
            self.captureID = captureID
            self.nextSegmentIndex = 0

            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record)
            try session.setActive(true)
            try startSegmentLocked(index: 0)
            scheduleRotationLocked()
        }
    }

    /// Stops recording and finalizes the in-flight segment as the last one.
    /// Returns the total number of segments produced.
    @discardableResult
    func stop() -> Int {
        queue.sync {
            rotationTimer?.cancel()
            rotationTimer = nil
            let count = nextSegmentIndex
            finalizeSegmentLocked(isFinal: true)
            try? AVAudioSession.sharedInstance().setActive(false)
            captureID = nil
            return count
        }
    }

    // MARK: - Internals (queue-confined)

    private var recorderSettings: [String: Any] {
        [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: Self.requestedSampleRate,
            AVNumberOfChannelsKey: Self.requestedChannels,
            AVEncoderBitRateKey: Self.requestedBitRate
        ]
    }

    private func startSegmentLocked(index: Int) throws {
        guard let captureID else { return }
        try store.createCaptureDirectory(captureID)
        let url = segmentURL(captureID: captureID, index: index)
        let recorder = try AVAudioRecorder(url: url, settings: recorderSettings)
        recorder.delegate = self
        recorder.prepareToRecord()
        guard recorder.record() else {
            throw NSError(
                domain: "com.phequals7.muesli.watch.recorder",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "AVAudioRecorder failed to start"]
            )
        }
        store.applyProtection(to: url)
        self.recorder = recorder
    }

    private func scheduleRotationLocked() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + segmentDuration)
        timer.setEventHandler { [weak self] in
            self?.rotateSegment()
        }
        timer.resume()
        rotationTimer = timer
    }

    private func rotateSegment() {
        queue.async { [weak self] in
            guard let self, captureID != nil else { return }
            finalizeSegmentLocked(isFinal: false)
            nextSegmentIndex += 1
            do {
                try startSegmentLocked(index: nextSegmentIndex)
                scheduleRotationLocked()
            } catch {
                onError?("rotationFailed")
            }
        }
    }

    /// Closes the current file, hashes it, and emits its descriptor. The
    /// bytes are already durable — the recorder wrote them straight into
    /// the store.
    private func finalizeSegmentLocked(isFinal: Bool) {
        guard let captureID, let recorder else { return }
        let url = recorder.url
        // The negotiated format BEFORE stop, while the recorder is alive.
        let negotiated = recorder.format
        recorder.stop()
        self.recorder = nil

        guard let data = try? Data(contentsOf: url) else {
            onError?("segmentUnavailable")
            return
        }
        let descriptor = WatchAudioSegmentDescriptor(
            captureID: captureID,
            index: nextSegmentIndex,
            byteCount: data.count,
            sha256Hex: WatchIntegrity.sha256Hex(data),
            format: WatchAudioFormat(
                container: "m4a",
                codec: "aac-lc",
                sampleRateHz: negotiated.sampleRate,
                channelCount: Int(negotiated.channelCount),
                bitRatebps: Self.requestedBitRate
            ),
            isFinal: isFinal
        )
        onSegmentFinalized?(descriptor)
    }

    private func segmentURL(captureID: UUID, index: Int) -> URL {
        // Mirror the store's naming without exposing its private paths:
        // derive via a temporary write handle instead.
        store.segmentFileURL(captureID, index: index)
    }
}

extension WatchSegmentedRecorder: AVAudioRecorderDelegate {
    nonisolated func audioRecorderEncodeErrorDidOccur(
        _ recorder: AVAudioRecorder,
        error: Error?
    ) {
        onError?("encodeError")
    }
}
