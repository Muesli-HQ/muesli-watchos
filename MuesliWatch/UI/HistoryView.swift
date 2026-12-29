import SwiftUI
import WatchShared

/// The compact Watch history: the 20 most recent Watch-originated
/// captures. Voice notes surface up to 600 transcript characters; meetings
/// surface title, duration, word count, and status.
struct HistoryView: View {
    @EnvironmentObject private var coordinator: WatchCaptureCoordinator

    var body: some View {
        List(coordinator.history) { record in
            CaptureRow(record: record)
                .listRowBackground(Color.clear)
        }
        .listStyle(.carousel)
        .overlay {
            if coordinator.history.isEmpty {
                VStack(spacing: MuesliWatchTheme.spacing8) {
                    Image("MuesliAppIcon")
                        .resizable()
                        .frame(width: 32, height: 32)
                        .clipShape(RoundedRectangle(
                            cornerRadius: MuesliWatchTheme.cornerSmall,
                            style: .continuous
                        ))
                    Text("No captures yet")
                        .font(MuesliWatchTheme.callout())
                        .foregroundStyle(MuesliWatchTheme.textSecondary)
                }
            }
        }
        .background(MuesliWatchTheme.backgroundBase)
    }
}

private struct CaptureRow: View {
    let record: WatchCaptureRecord

    var body: some View {
        VStack(alignment: .leading, spacing: MuesliWatchTheme.spacing4) {
            HStack {
                Text(title)
                    .font(MuesliWatchTheme.headline())
                    .foregroundStyle(MuesliWatchTheme.textPrimary)
                    .lineLimit(1)
                Spacer()
                statusChip
            }
            Text(detailLine)
                .font(MuesliWatchTheme.caption())
                .foregroundStyle(MuesliWatchTheme.textSecondary)
            if let preview = transcriptPreview, !preview.isEmpty {
                Text(preview)
                    .font(MuesliWatchTheme.callout())
                    .foregroundStyle(MuesliWatchTheme.textSecondary)
                    .lineLimit(4)
                    .padding(.top, MuesliWatchTheme.spacing4)
            } else if record.state == .failed, let reason = record.failureReason, !reason.isEmpty {
                Text(reason)
                    .font(MuesliWatchTheme.caption())
                    .foregroundStyle(MuesliWatchTheme.destructive)
                    .lineLimit(2)
            }
        }
        .padding(MuesliWatchTheme.spacing8)
        .muesliWatchSurface(
            cornerRadius: MuesliWatchTheme.cornerSmall,
            tint: statusTint
        )
    }

    private var title: String {
        record.result?.resolvedTitle ?? record.manifest.resolvedTitle
    }

    private var transcriptPreview: String? {
        guard record.manifest.kind == .quickDictation else { return nil }
        return record.result?.transcriptPreview
    }

    private var detailLine: String {
        let duration = formattedDuration(
            record.result?.durationSeconds ?? record.manifest.durationSeconds
        )
        let micTag = (record.result?.source ?? record.manifest.source) == .watchRemoteIPhone
            ? " · iPhone mic"
            : ""
        switch record.manifest.kind {
        case .quickDictation:
            return "\(duration) · \(formattedDate(record.manifest.startedAt))\(micTag)"
        case .meeting:
            if let result = record.result {
                return "\(duration) · \(result.wordCount) words\(micTag)"
            }
            return "\(duration)\(micTag)"
        }
    }

    private var statusChip: some View {
        Text(statusLabel)
            .font(MuesliWatchTheme.captionMedium())
            .foregroundStyle(statusTint)
            .padding(.horizontal, MuesliWatchTheme.spacing8)
            .padding(.vertical, MuesliWatchTheme.spacing4 / 2)
            .background(statusTint.opacity(0.14), in: Capsule())
    }

    private var statusLabel: String {
        switch record.state {
        case .recording: "Recording"
        case .queued: "Queued"
        case .transferring: "Sending"
        case .imported: "On iPhone"
        case .transcribing: "Transcribing"
        case .completed: "Done"
        case .failed: "Failed"
        }
    }

    private var statusTint: Color {
        switch record.state {
        case .recording:
            MuesliWatchTheme.recording
        case .queued:
            MuesliWatchTheme.textSecondary
        case .transferring:
            MuesliWatchTheme.brandBlue
        case .imported, .completed:
            MuesliWatchTheme.syncGreen
        case .transcribing:
            MuesliWatchTheme.transcribing
        case .failed:
            MuesliWatchTheme.destructive
        }
    }

    private func formattedDuration(_ seconds: Double) -> String {
        let total = Int(seconds)
        let minutes = total / 60
        let secs = total % 60
        if minutes >= 60 {
            return String(format: "%dh %02dm", minutes / 60, minutes % 60)
        }
        return String(format: "%d:%02d", minutes, secs)
    }

    private func formattedDate(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }
}
