import SwiftUI
import WatchShared

/// Bare-bones dev-harness UI: proves the capture → transfer → receipt →
/// history loop and remote iPhone Mic control end to end. Not a product surface.
struct HarnessRootView: View {
    @EnvironmentObject private var coordinator: WatchImportCoordinator

    private let brandBlue = Color(red: 0x69 / 255.0, green: 0xA1 / 255.0, blue: 1.0)

    var body: some View {
        NavigationStack {
            List {
                Section("Watch Connectivity") {
                    Label(
                        connectivitySummary,
                        systemImage: "applewatch.radiowaves.left.and.right"
                    )
                    .foregroundStyle(coordinator.isWatchReachable ? brandBlue : .secondary)

                    HStack {
                        Text("Paired")
                        Spacer()
                        Text(coordinator.isWatchPaired ? "Yes" : "No")
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        Text("Watch App Installed")
                        Spacer()
                        Text(coordinator.isWatchAppInstalled ? "Yes" : "No")
                            .foregroundStyle(.secondary)
                    }
                }

                Section("Simulated iPhone Mic") {
                    Picker("iPhone Mic Readiness", selection: $coordinator.simulatedMicMode) {
                        ForEach(WatchImportCoordinator.SimulatedMicMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)

                    if let remote = coordinator.activeRemoteCapture {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Image(systemName: "waveform.circle.fill")
                                    .foregroundStyle(brandBlue)
                                Text(
                                    remote.kind == .meeting
                                        ? "Remote Meeting Active"
                                        : "Remote Quick Note Active"
                                )
                                .font(.headline)
                                Spacer()
                                TimelineView(.periodic(from: remote.startedAt, by: 1)) { context in
                                    Text(elapsedString(from: remote.startedAt, to: context.date))
                                        .font(.subheadline.monospacedDigit())
                                        .foregroundStyle(brandBlue)
                                }
                            }
                            HStack(spacing: 12) {
                                Button("Stop & Transcribe") {
                                    coordinator.stopActiveRemoteCapture()
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(brandBlue)

                                Button("Cancel", role: .destructive) {
                                    coordinator.cancelActiveRemoteCapture()
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                        .padding(.vertical, 4)
                    } else {
                        Text("Controls the `WatchPhoneAvailability` state published to Apple Watch.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("Watch Captures") {
                    if coordinator.jobs.isEmpty {
                        Text("Record on the Watch to see imports here.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(coordinator.jobs) { job in
                            JobRow(job: job) {
                                coordinator.retryJob(job.captureID)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Muesli Watch Harness")
        }
    }

    private var connectivitySummary: String {
        if coordinator.isWatchReachable {
            return "Apple Watch reachable"
        }
        if coordinator.isWatchPaired && coordinator.isWatchAppInstalled {
            return "Apple Watch paired — transfers queue while unreachable"
        }
        return "Apple Watch not reachable — transfers queue"
    }

    private func elapsedString(from start: Date, to now: Date) -> String {
        let total = max(0, Int(now.timeIntervalSince(start)))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}

private struct JobRow: View {
    let job: WatchImportJob
    let onRetry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(job.manifest?.resolvedTitle ?? "Watch Capture")
                    .font(.headline)
                Spacer()
                Text(stateLabel)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(stateColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(stateColor.opacity(0.14), in: Capsule())
            }
            Text(detailLine)
                .font(.caption)
                .foregroundStyle(.secondary)
            if let preview = job.result?.transcriptPreview, !preview.isEmpty {
                Text(preview)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }
            if let failure = job.failureReason {
                HStack {
                    Text("Failure: \(failure)")
                        .font(.caption)
                        .foregroundStyle(.red)
                    Spacer()
                    if job.state == .failed && job.allExpectedSegmentsVerified {
                        Button("Retry", action: onRetry)
                            .font(.caption.weight(.medium))
                            .buttonStyle(.bordered)
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var stateLabel: String {
        switch job.state {
        case .receiving: "Receiving"
        case .staged: "Staged"
        case .queued: "Queued"
        case .transcribing: "Transcribing"
        case .completed: "Done"
        case .failed: "Failed"
        }
    }

    private var stateColor: Color {
        switch job.state {
        case .receiving, .queued:
            .secondary
        case .staged:
            Color(red: 0x69 / 255.0, green: 0xA1 / 255.0, blue: 1.0)
        case .transcribing:
            Color(red: 0x6B / 255.0, green: 0xA3 / 255.0, blue: 0xF7 / 255.0)
        case .completed:
            Color(red: 0x34 / 255.0, green: 0xD8 / 255.0, blue: 0xC3 / 255.0)
        case .failed:
            .red
        }
    }

    private var detailLine: String {
        var parts: [String] = []
        if let kind = job.manifest?.kind {
            parts.append(kind == .meeting ? "Meeting" : "Quick note")
        }
        let verified = job.verifiedSegments.count
        if let expected = job.expectedSegmentCount {
            parts.append("\(verified)/\(expected) segments")
        } else if verified > 0 {
            parts.append("\(verified) segment\(verified == 1 ? "" : "s")")
        }
        if let result = job.result {
            parts.append("\(result.wordCount) words")
        }
        if let source = job.manifest?.source {
            parts.append("source: \(source.rawValue)")
        }
        return parts.joined(separator: " · ")
    }
}
