import SwiftUI
import WatchShared

/// The compact Watch history: an on-Watch TinyASR Quick Notes status card
/// followed by the 20 most recent Watch-originated captures. Voice notes
/// surface up to 600 transcript characters; meetings surface title, duration,
/// word count, and status.
struct HistoryView: View {
    @EnvironmentObject private var coordinator: WatchCaptureCoordinator

    var body: some View {
        List {
            OnWatchTinyASRCard(
                modelStore: coordinator.tinyASRModelStore,
                onRemove: { coordinator.removeOnWatchModel() }
            )
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 4, leading: 2, bottom: 6, trailing: 2))

            if coordinator.history.isEmpty {
                VStack(spacing: 4) {
                    Image("MuesliAppIcon")
                        .resizable()
                        .frame(width: 28, height: 28)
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
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 2, leading: 2, bottom: 4, trailing: 2))
            } else {
                ForEach(coordinator.history) { record in
                    CaptureRow(record: record)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 4, leading: 2, bottom: 4, trailing: 2))
                }
            }
        }
        .listStyle(.carousel)
        .navigationTitle("History")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct OnWatchTinyASRCard: View {
    @ObservedObject var modelStore: WatchTinyASRModelStore
    let onRemove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("On-Watch Quick Notes")
                .font(MuesliWatchTheme.font(size: 12, weight: .semibold, relativeTo: .callout))
                .foregroundStyle(MuesliWatchTheme.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)

            switch modelStore.state {
            case .notDownloaded:
                HStack(spacing: 6) {
                    Text("TinyASR · 34 MB")
                        .font(MuesliWatchTheme.statusLine())
                        .foregroundStyle(MuesliWatchTheme.textSecondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Spacer(minLength: 4)
                    Button {
                        modelStore.downloadDefaultPack()
                    } label: {
                        Text("Download")
                            .font(MuesliWatchTheme.chip())
                            .foregroundStyle(MuesliWatchTheme.onAccent)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(MuesliWatchTheme.brandBlue, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

            case .downloading(let progress, let label):
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 4) {
                        Text(label)
                            .font(MuesliWatchTheme.statusLine())
                            .foregroundStyle(MuesliWatchTheme.textSecondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        Spacer(minLength: 4)
                        Text("\(Int((progress * 100).rounded()))%")
                            .font(MuesliWatchTheme.chip())
                            .foregroundStyle(MuesliWatchTheme.brandBlue)
                            .monospacedDigit()
                    }
                    ProgressView(value: progress)
                        .tint(MuesliWatchTheme.brandBlue)
                    HStack {
                        Spacer()
                        Button {
                            modelStore.cancelDownload()
                        } label: {
                            Text("Cancel")
                                .font(MuesliWatchTheme.chip())
                                .foregroundStyle(MuesliWatchTheme.textSecondary)
                        }
                        .buttonStyle(.plain)
                    }
                }

            case .ready:
                HStack(alignment: .center, spacing: 6) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(MuesliWatchTheme.syncGreen)
                                .frame(width: 6, height: 6)
                            Text("TinyASR Ready")
                                .font(MuesliWatchTheme.font(size: 11, weight: .semibold, relativeTo: .caption2))
                                .foregroundStyle(MuesliWatchTheme.syncGreen)
                                .lineLimit(1)
                        }
                        Text("Live text on Watch")
                            .font(MuesliWatchTheme.font(size: 10, relativeTo: .caption2))
                            .foregroundStyle(MuesliWatchTheme.textSecondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Button(role: .destructive) {
                        onRemove()
                    } label: {
                        Text("Remove")
                            .font(MuesliWatchTheme.chip())
                            .foregroundStyle(MuesliWatchTheme.destructive)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                            .background(MuesliWatchTheme.destructiveSubtle, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

            case .failed(let reason):
                HStack(spacing: 6) {
                    Text(reason)
                        .font(MuesliWatchTheme.font(size: 10, weight: .medium, relativeTo: .caption2))
                        .foregroundStyle(MuesliWatchTheme.destructive)
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    Button {
                        modelStore.downloadDefaultPack()
                    } label: {
                        Text("Retry")
                            .font(MuesliWatchTheme.chip())
                            .foregroundStyle(MuesliWatchTheme.onAccent)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(MuesliWatchTheme.brandBlue, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .muesliWatchSurface(cornerRadius: MuesliWatchTheme.cornerSmall)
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
        let preview = record.displayTranscriptPreview
        return preview.isEmpty ? nil : preview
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
