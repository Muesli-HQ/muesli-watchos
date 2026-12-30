import SwiftUI
import WatchShared

/// The compact Watch history: the 20 most recent Watch-originated
/// captures. Voice notes surface up to 600 transcript characters; meetings
/// surface title, duration, word count, and status.
struct HistoryView: View {
    @EnvironmentObject private var coordinator: WatchCaptureCoordinator

    var body: some View {
        Group {
            if coordinator.history.isEmpty {
                VStack(spacing: 6) {
                    Image("MuesliAppIcon")
                        .resizable()
                        .frame(width: 34, height: 34)
                        .clipShape(RoundedRectangle(
                            cornerRadius: MuesliWatchTheme.cornerSmall,
                            style: .continuous
                        ))
                    Text("No captures yet")
                        .font(MuesliWatchTheme.font(size: 13, weight: .semibold, relativeTo: .callout))
                        .foregroundStyle(MuesliWatchTheme.textPrimary)
                    Text("Record a note or meeting")
                        .font(MuesliWatchTheme.font(size: 11, relativeTo: .caption2))
                        .foregroundStyle(MuesliWatchTheme.textTertiary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, 8)
            } else {
                List(coordinator.history) { record in
                    CaptureRow(record: record)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 4, leading: 2, bottom: 4, trailing: 2))
                }
                .listStyle(.carousel)
            }
        }
        .navigationTitle("History")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct CaptureRow: View {
    let record: WatchCaptureRecord

    var body: some View {
        VStack(alignment: .leading, spacing: MuesliWatchTheme.spacing4) {
            HStack(spacing: 4) {
                Text(title)
                    .font(MuesliWatchTheme.font(size: 13, weight: .semibold, relativeTo: .callout))
                    .foregroundStyle(MuesliWatchTheme.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                statusChip
            }
            Text(detailLine)
                .font(MuesliWatchTheme.font(size: 11, relativeTo: .caption2))
                .foregroundStyle(MuesliWatchTheme.textSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            if let preview = transcriptPreview, !preview.isEmpty {
                Text(preview)
                    .font(MuesliWatchTheme.caption())
                    .foregroundStyle(MuesliWatchTheme.textSecondary)
                    .lineLimit(4)
                    .padding(.top, 2)
            } else if record.state == .failed, let reason = record.failureReason, !reason.isEmpty {
                Text(reason)
                    .font(MuesliWatchTheme.statusLine())
                    .foregroundStyle(MuesliWatchTheme.destructive)
                    .lineLimit(2)
            }
        }
        .padding(8)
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
            .font(MuesliWatchTheme.chip())
            .foregroundStyle(statusTint)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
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
