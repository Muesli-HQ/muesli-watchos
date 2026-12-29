import SwiftUI
import WatchShared

/// The capture surface: Muesli's record button, kind selection, elapsed
/// time, queue state, and warn-only storage/battery banners.
struct RecordView: View {
    @EnvironmentObject private var coordinator: WatchCaptureCoordinator
    @State private var kind: WatchCaptureKind = .quickDictation

    var body: some View {
        ScrollView {
            VStack(spacing: MuesliWatchTheme.spacing12) {
                header
                recordButton
                if coordinator.activeRecording == nil {
                    kindPicker
                }
                statusArea
            }
            .padding(.horizontal, MuesliWatchTheme.spacing12)
            .padding(.vertical, MuesliWatchTheme.spacing8)
        }
        .background(MuesliWatchTheme.backgroundBase)
    }

    private var header: some View {
        HStack(spacing: MuesliWatchTheme.spacing8) {
            Image("MuesliAppIcon")
                .resizable()
                .frame(width: 20, height: 20)
                .clipShape(RoundedRectangle(
                    cornerRadius: MuesliWatchTheme.cornerSmall / 2,
                    style: .continuous
                ))
            Text("Muesli")
                .font(MuesliWatchTheme.title3())
                .foregroundStyle(MuesliWatchTheme.textPrimary)
            Spacer()
        }
    }

    private var recordButton: some View {
        let isRecording = coordinator.activeRecording != nil
        return Button {
            if isRecording {
                coordinator.stop()
            } else {
                coordinator.start(kind: kind)
            }
        } label: {
            ZStack {
                Circle()
                    .fill(isRecording ? MuesliWatchTheme.destructive : MuesliWatchTheme.brandBlue)
                    .frame(width: 64, height: 64)
                    .shadow(color: .black.opacity(0.22), radius: 8, x: 0, y: 4)
                Image(systemName: isRecording ? "stop.fill" : "mic.fill")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(MuesliWatchTheme.textPrimary)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isRecording ? "Stop recording" : "Start recording")
    }

    private var kindPicker: some View {
        Picker("Capture kind", selection: $kind) {
            Text("Quick Note").tag(WatchCaptureKind.quickDictation)
            Text("Meeting").tag(WatchCaptureKind.meeting)
        }
        .pickerStyle(.inline)
        .labelsHidden()
        .tint(MuesliWatchTheme.brandBlue)
    }

    @ViewBuilder
    private var statusArea: some View {
        VStack(spacing: MuesliWatchTheme.spacing8) {
            if let active = coordinator.activeRecording {
                TimelineView(.periodic(from: active.startedAt, by: 1)) { context in
                    Text(elapsedString(from: active.startedAt, to: context.date))
                        .font(MuesliWatchTheme.headline())
                        .foregroundStyle(MuesliWatchTheme.brandBlue)
                        .monospacedDigit()
                }
                Text(active.kind == .meeting ? "Recording meeting…" : "Recording quick note…")
                    .font(MuesliWatchTheme.caption())
                    .foregroundStyle(MuesliWatchTheme.textSecondary)
            } else if coordinator.pendingCount > 0 {
                Label(
                    "\(coordinator.pendingCount) capture\(coordinator.pendingCount == 1 ? "" : "s") waiting for iPhone",
                    systemImage: "iphone.radiowaves.left.and.right"
                )
                .font(MuesliWatchTheme.captionMedium())
                .foregroundStyle(MuesliWatchTheme.textSecondary)
                .padding(MuesliWatchTheme.spacing8)
                .muesliWatchSurface(
                    cornerRadius: MuesliWatchTheme.cornerSmall,
                    tint: MuesliWatchTheme.brandBlue
                )
            }

            if coordinator.permissionDenied {
                Text("Microphone access is off. Enable it in Settings to record.")
                    .font(MuesliWatchTheme.caption())
                    .foregroundStyle(MuesliWatchTheme.destructive)
                    .multilineTextAlignment(.center)
            }

            ForEach(coordinator.warnings, id: \.self) { warning in
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .font(MuesliWatchTheme.caption())
                    .foregroundStyle(MuesliWatchTheme.textSecondary)
                    .multilineTextAlignment(.center)
            }

            if let availability = coordinator.availability {
                Text(phoneStatusLine(availability))
                    .font(MuesliWatchTheme.caption())
                    .foregroundStyle(MuesliWatchTheme.textTertiary)
            }
        }
    }

    private func phoneStatusLine(_ availability: WatchPhoneAvailability) -> String {
        if availability.canOfferRemoteMicrophone {
            return "iPhone ready"
        }
        switch availability.microphoneReadiness {
        case .ready:
            return availability.isReachable ? "iPhone connected" : "iPhone not reachable"
        case .recorderBusy, .engineBusy:
            return "iPhone busy — captures will queue"
        case .microphoneUnauthorized:
            return "iPhone microphone unavailable"
        case .unavailable:
            return "iPhone unavailable — captures will queue"
        }
    }

    private func elapsedString(from start: Date, to now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(start)))
        let hours = seconds / 3600
        let minutes = (seconds % 3600) / 60
        let secs = seconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%02d:%02d", minutes, secs)
    }
}
