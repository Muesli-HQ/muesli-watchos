import Foundation

/// Injectable on-device Watch transcription seam (for example, TinyASR INT4
/// + Silero VAD delivering instant on-wrist Quick Note live feedback).
///
/// Implementations run inference on a dedicated background queue and emit
/// interim text updates through `onPartialTranscript`.
protocol WatchOnDeviceTranscribing: AnyObject, Sendable {
    var isAvailable: Bool { get }
    var engineIdentifier: String { get }

    /// Invoked whenever new partial or interim transcription text is ready.
    var onPartialTranscript: (@Sendable (String) -> Void)? { get set }

    func beginSession()
    func feedAudio(samples: [Float])
    func finishSession() async -> String?
    func cancelSession()
}

/// Default no-op transcriber used when no on-Watch ASR model is installed.
final class NoOpWatchTranscriber: WatchOnDeviceTranscribing, @unchecked Sendable {
    let isAvailable = false
    let engineIdentifier = "none"
    var onPartialTranscript: (@Sendable (String) -> Void)?

    func beginSession() {}
    func feedAudio(samples: [Float]) {}
    func finishSession() async -> String? { nil }
    func cancelSession() {}
}
