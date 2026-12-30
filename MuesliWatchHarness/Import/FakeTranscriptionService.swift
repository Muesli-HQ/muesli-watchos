import Foundation
import WatchShared

/// FAKE transcription for the companion harness. Produces a deterministic,
/// clearly-marked placeholder result so the full capture → transfer →
/// receipt → history loop is demonstrable without duplicating Muesli's
/// inference engine. Real on-device inference arrives when muesli-ios
/// integrates this receiver (its FluidAudio stack stays in muesli-ios).
enum FakeTranscriptionService {
    /// Simulated engine latency so queue/transcribing states are visible.
    static let simulatedLatency: Duration = .seconds(2)

    static func transcribe(job: WatchImportJob) -> WatchResultSummary {
        let kind = job.manifest?.kind ?? .quickDictation
        let title = job.manifest?.resolvedTitle ?? kind.defaultTitle
        let duration = job.manifest?.durationSeconds ?? 0
        let segments = job.verifiedSegments.count

        if let localTranscript = job.manifest?.onWatchTranscript?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !localTranscript.isEmpty
        {
            return WatchResultSummary(
                captureID: job.captureID,
                kind: kind,
                source: job.manifest?.source ?? .watch,
                terminalState: .completed,
                resolvedTitle: title,
                durationSeconds: duration,
                wordCount: localTranscript.split(separator: " ").count,
                transcriptPreview: localTranscript
            )
        }

        let transcript = """
        [LOCAL PLACEHOLDER — harness fake, not real inference] \
        This \(kind == .meeting ? "meeting" : "quick note") was captured on Apple Watch, \
        transferred as \(segments) AAC segment\(segments == 1 ? "" : "s"), verified by SHA-256, \
        and staged durably on iPhone. Duration \(Int(duration)) seconds. \
        Real on-device transcription is provided by the Muesli iPhone app \
        once muesli-ios consumes this receiver.
        """

        return WatchResultSummary(
            captureID: job.captureID,
            kind: kind,
            source: job.manifest?.source ?? .watch,
            terminalState: .completed,
            resolvedTitle: title,
            durationSeconds: duration,
            wordCount: transcript.split(separator: " ").count,
            transcriptPreview: transcript
        )
    }
}
