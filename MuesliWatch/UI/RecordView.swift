import SwiftUI
import WatchShared

/// The capture surface: Muesli's record button, kind & microphone selectors,
/// safe meeting stop guard, elapsed time, queue state, and truthful status
/// banners. Watch Microphone is always the default, offline-capable path.
struct RecordView: View {
    @EnvironmentObject private var coordinator: WatchCaptureCoordinator
    @State private var kind: WatchCaptureKind = .quickDictation
    @State private var microphone: WatchCaptureCoordinator.CaptureMicrophoneSource = .watch
    @State private var showStopMeetingConfirmation = false
    @State private var showCancelRemoteConfirmation = false

    var body: some View {
        ScrollView {
            VStack(spacing: MuesliWatchTheme.spacing12) {
                header
                recordButton
                if let active = coordinator.activeRecording {
                    activeControls(for: active)
                } else {
                    kindPicker
                    microphoneSelector
                }
                statusArea
            }
            .padding(.horizontal, MuesliWatchTheme.spacing12)
            .padding(.vertical, MuesliWatchTheme.spacing8)
        }
        .background(MuesliWatchTheme.backgroundBase)
        .confirmationDialog(
            "Stop meeting?",
            isPresented: $showStopMeetingConfirmation,
            titleVisibility: .visible
        ) {
            Button("Stop Meeting", role: .destructive) {
                coordinator.stop()
            }
            Button("Keep Recording", role: .cancel) {}
        } message: {
            Text(
                coordinator.activeRecording?.isRemoteIPhone == true
                    ? "Stops the active meeting recording on your iPhone."
                    : "Finalizes and queues this meeting for iPhone transcription."
            )
        }
        .confirmationDialog(
            "Cancel iPhone recording?",
            isPresented: $showCancelRemoteConfirmation,
            titleVisibility: .visible
        ) {
            Button("Cancel Recording", role: .destructive) {
                coordinator.cancelRemoteCapture()
            }
            Button("Keep Recording", role: .cancel) {}
        }
    }

    // MARK: - Header & Primary Action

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

    private var canStartCurrentSelection: Bool {
        guard !coordinator.isStartingRemoteCapture else { return false }
        switch microphone {
        case .watch:
            return true
        case .iPhone:
            return coordinator.canOfferRemoteMicrophone
        }
    }

    private var quickNoteDoubleTapEnabled: Bool {
        if let active = coordinator.activeRecording {
            return active.kind == .quickDictation
        }
        return kind == .quickDictation && canStartCurrentSelection
    }

    private var recordButton: some View {
        let isRecording = coordinator.activeRecording != nil
        let isDisabled = !isRecording && !canStartCurrentSelection

        return Button {
            if let active = coordinator.activeRecording {
                if active.kind == .meeting {
                    showStopMeetingConfirmation = true
                } else {
                    coordinator.stop()
                }
            } else {
                coordinator.start(kind: kind, microphone: microphone)
            }
        } label: {
            ZStack {
                Circle()
                    .fill(buttonFillColor(isRecording: isRecording, isDisabled: isDisabled))
                    .frame(width: 64, height: 64)
                    .shadow(color: .black.opacity(0.22), radius: 8, x: 0, y: 4)
                if coordinator.isStartingRemoteCapture {
                    ProgressView()
                        .tint(MuesliWatchTheme.textPrimary)
                } else {
                    Image(systemName: primaryButtonIcon(isRecording: isRecording))
                        .font(.system(size: 24, weight: .semibold))
                        .foregroundStyle(
                            isDisabled ? MuesliWatchTheme.textTertiary : MuesliWatchTheme.textPrimary
                        )
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .applyQuickNotePrimaryHandGesture(enabled: quickNoteDoubleTapEnabled)
        .accessibilityLabel(primaryAccessibilityLabel(isRecording: isRecording))
    }

    private func buttonFillColor(isRecording: Bool, isDisabled: Bool) -> Color {
        if isRecording {
            return MuesliWatchTheme.destructive
        }
        if isDisabled {
            return MuesliWatchTheme.surfacePrimary
        }
        return MuesliWatchTheme.brandBlue
    }

    private func primaryButtonIcon(isRecording: Bool) -> String {
        if isRecording {
            return "stop.fill"
        }
        return microphone == .iPhone ? "iphone.radiowaves.left.and.right" : "mic.fill"
    }

    private func primaryAccessibilityLabel(isRecording: Bool) -> String {
        if isRecording {
            return coordinator.activeRecording?.kind == .meeting
                ? "Stop meeting recording"
                : "Stop quick note recording"
        }
        let micName = microphone == .iPhone ? "iPhone microphone" : "Watch microphone"
        let kindName = kind == .meeting ? "meeting" : "quick note"
        return "Start \(kindName) on \(micName)"
    }

    // MARK: - Selectors

    private var kindPicker: some View {
        Picker("Capture kind", selection: $kind) {
            Text("Quick Note").tag(WatchCaptureKind.quickDictation)
            Text("Meeting").tag(WatchCaptureKind.meeting)
        }
        .pickerStyle(.inline)
        .labelsHidden()
        .tint(MuesliWatchTheme.brandBlue)
    }

    private var microphoneSelector: some View {
        VStack(alignment: .leading, spacing: MuesliWatchTheme.spacing4) {
            HStack(spacing: MuesliWatchTheme.spacing8) {
                micPill(
                    source: .watch,
                    icon: "applewatch",
                    enabled: true
                )
                micPill(
                    source: .iPhone,
                    icon: "iphone",
                    enabled: coordinator.canOfferRemoteMicrophone
                )
            }
            Text(coordinator.remoteMicrophoneStatusDescription)
                .font(MuesliWatchTheme.caption())
                .foregroundStyle(
                    coordinator.canOfferRemoteMicrophone
                        ? MuesliWatchTheme.syncGreen
                        : MuesliWatchTheme.textTertiary
                )
                .frame(maxWidth: .infinity, alignment: .center)
                .multilineTextAlignment(.center)
        }
    }

    private func micPill(
        source: WatchCaptureCoordinator.CaptureMicrophoneSource,
        icon: String,
        enabled: Bool
    ) -> some View {
        let isSelected = microphone == source
        return Button {
            guard enabled else { return }
            microphone = source
        } label: {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                Text(source.title)
                    .font(MuesliWatchTheme.captionMedium())
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .foregroundStyle(
                !enabled
                    ? MuesliWatchTheme.textTertiary
                    : (isSelected ? MuesliWatchTheme.textPrimary : MuesliWatchTheme.textSecondary)
            )
            .background(
                RoundedRectangle(cornerRadius: MuesliWatchTheme.cornerSmall, style: .continuous)
                    .fill(isSelected ? MuesliWatchTheme.surfaceSelected : MuesliWatchTheme.surfacePrimary.opacity(0.6))
            )
            .overlay(
                RoundedRectangle(cornerRadius: MuesliWatchTheme.cornerSmall, style: .continuous)
                    .strokeBorder(
                        isSelected ? MuesliWatchTheme.brandBlue : MuesliWatchTheme.surfaceBorder,
                        lineWidth: 1
                    )
            )
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1.0 : 0.55)
    }

    // MARK: - Active Recording Controls

    @ViewBuilder
    private func activeControls(for active: WatchCaptureCoordinator.ActiveRecording) -> some View {
        VStack(spacing: MuesliWatchTheme.spacing4) {
            TimelineView(.periodic(from: active.startedAt, by: 1)) { context in
                Text(elapsedString(from: active.startedAt, to: context.date))
                    .font(MuesliWatchTheme.headline())
                    .foregroundStyle(MuesliWatchTheme.brandBlue)
                    .monospacedDigit()
            }

            Label(
                active.isRemoteIPhone ? "iPhone Mic" : "Watch Mic",
                systemImage: active.isRemoteIPhone ? "iphone" : "applewatch"
            )
            .font(MuesliWatchTheme.captionMedium())
            .foregroundStyle(MuesliWatchTheme.textPrimary)

            Text(activeStatusText(for: active))
                .font(MuesliWatchTheme.caption())
                .foregroundStyle(MuesliWatchTheme.textSecondary)
                .multilineTextAlignment(.center)

            if active.isRemoteIPhone {
                Button(role: .destructive) {
                    if active.kind == .meeting {
                        showCancelRemoteConfirmation = true
                    } else {
                        coordinator.cancelRemoteCapture()
                    }
                } label: {
                    Text("Cancel")
                        .font(MuesliWatchTheme.captionMedium())
                }
                .buttonStyle(.bordered)
                .tint(MuesliWatchTheme.destructive)
                .padding(.top, MuesliWatchTheme.spacing4)
            }
        }
    }

    private func activeStatusText(for active: WatchCaptureCoordinator.ActiveRecording) -> String {
        if coordinator.isRecordingInterrupted {
            return "Interrupted — waiting to resume…"
        }
        if active.isRemoteIPhone {
            if coordinator.isRemoteStopQueued {
                return "Stop queued for iPhone…"
            }
            return active.kind == .meeting
                ? "Recording meeting on iPhone…"
                : "Recording quick note on iPhone…"
        }
        return active.kind == .meeting
            ? "Recording meeting… (tap Stop to confirm)"
            : "Recording quick note…"
    }

    // MARK: - Status & Banners

    @ViewBuilder
    private var statusArea: some View {
        VStack(spacing: MuesliWatchTheme.spacing8) {
            if coordinator.isStartingRemoteCapture {
                Text("Starting on iPhone…")
                    .font(MuesliWatchTheme.captionMedium())
                    .foregroundStyle(MuesliWatchTheme.brandBlue)
            }

            if let fallback = coordinator.remoteFallbackBanner {
                VStack(spacing: MuesliWatchTheme.spacing4) {
                    Label(fallback, systemImage: "exclamationmark.triangle.fill")
                        .font(MuesliWatchTheme.caption())
                        .foregroundStyle(MuesliWatchTheme.textPrimary)
                        .multilineTextAlignment(.center)
                    HStack(spacing: MuesliWatchTheme.spacing8) {
                        if coordinator.isPhoneReachable, coordinator.activeRecording?.isRemoteIPhone == true {
                            Button("Retry Stop") {
                                coordinator.stopRemoteCapture()
                            }
                            .font(MuesliWatchTheme.captionMedium())
                            .buttonStyle(.bordered)
                            .tint(MuesliWatchTheme.brandBlue)
                        }
                        Button("Dismiss") {
                            coordinator.dismissRemoteFallbackState()
                        }
                        .font(MuesliWatchTheme.captionMedium())
                        .buttonStyle(.bordered)
                    }
                }
                .padding(MuesliWatchTheme.spacing8)
                .muesliWatchSurface(
                    cornerRadius: MuesliWatchTheme.cornerSmall,
                    tint: MuesliWatchTheme.destructive
                )
            }

            if let banner = coordinator.statusBanner {
                Text(banner)
                    .font(MuesliWatchTheme.caption())
                    .foregroundStyle(MuesliWatchTheme.textSecondary)
                    .multilineTextAlignment(.center)
            }

            if coordinator.activeRecording == nil, coordinator.pendingCount > 0 {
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

private extension View {
    @ViewBuilder
    func applyQuickNotePrimaryHandGesture(enabled: Bool) -> some View {
        if #available(watchOS 11.0, *), enabled {
            self.handGestureShortcut(.primaryAction)
        } else {
            self
        }
    }
}
