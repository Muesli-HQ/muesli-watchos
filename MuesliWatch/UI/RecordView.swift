import SwiftUI
import WatchShared

/// The capture surface: Muesli's hero record button, live audio waveform,
/// optional on-Watch live transcript card, compact kind & microphone segmented
/// pills, safe meeting stop guard, elapsed time, and concise status line.
/// Watch Microphone is always the default, offline-capable path.
struct RecordView: View {
    @EnvironmentObject private var coordinator: WatchCaptureCoordinator
    @State private var kind: WatchCaptureKind = .quickDictation
    @State private var microphone: WatchCaptureCoordinator.CaptureMicrophoneSource = .watch
    @State private var showStopMeetingConfirmation = false
    @State private var showCancelRemoteConfirmation = false

    var body: some View {
        ScrollView {
            VStack(spacing: MuesliWatchTheme.spacing8) {
                recordButton
                    .padding(.top, 2)

                if let active = coordinator.activeRecording {
                    activeControls(for: active)
                } else {
                    VStack(spacing: 6) {
                        kindSelector
                        microphoneSelector
                    }
                }

                if !coordinator.liveOnWatchTranscript.isEmpty {
                    liveTranscriptCard(coordinator.liveOnWatchTranscript)
                }

                if hasAdditionalStatusContent {
                    statusArea
                }
            }
            .padding(.horizontal, 6)
            .padding(.bottom, 4)
        }
        .scrollBounceBehavior(.basedOnSize)
        .navigationTitle("Muesli")
        .navigationBarTitleDisplayMode(.inline)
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

    // MARK: - Primary Record Control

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

    private var isCompactLiveTranscriptActive: Bool {
        coordinator.activeRecording != nil && !coordinator.liveOnWatchTranscript.isEmpty
    }

    private var recordButton: some View {
        let isRecording = coordinator.activeRecording != nil
        let isDisabled = !isRecording && !canStartCurrentSelection
        let fillTint = buttonFillColor(isRecording: isRecording, isDisabled: isDisabled)
        let glyphColor = primaryGlyphColor(isRecording: isRecording, isDisabled: isDisabled)
        let outerSize: CGFloat = isCompactLiveTranscriptActive ? 54 : 72
        let innerSize: CGFloat = isCompactLiveTranscriptActive ? 46 : 60
        let iconSize: CGFloat = isCompactLiveTranscriptActive ? 17 : 22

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
                    .fill(ringColor(isRecording: isRecording, isDisabled: isDisabled))
                    .frame(width: outerSize, height: outerSize)

                Group {
                    if coordinator.isStartingRemoteCapture {
                        ProgressView()
                            .tint(glyphColor)
                    } else {
                        Image(systemName: primaryButtonIcon(isRecording: isRecording))
                            .font(.system(size: iconSize, weight: .semibold))
                            .foregroundStyle(glyphColor)
                    }
                }
                .frame(width: innerSize, height: innerSize)
                .muesliWatchProminentGlass(Circle(), tint: fillTint)
                .shadow(color: .black.opacity(0.28), radius: 6, x: 0, y: 3)
            }
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .applyQuickNotePrimaryHandGesture(enabled: quickNoteDoubleTapEnabled)
        .accessibilityLabel(primaryAccessibilityLabel(isRecording: isRecording))
    }

    private func ringColor(isRecording: Bool, isDisabled: Bool) -> Color {
        if isRecording {
            return MuesliWatchTheme.recordingStop.opacity(0.28)
        }
        if isDisabled {
            return MuesliWatchTheme.surfacePrimary.opacity(0.35)
        }
        return MuesliWatchTheme.brandBlue.opacity(0.18)
    }

    private func buttonFillColor(isRecording: Bool, isDisabled: Bool) -> Color {
        if isRecording {
            return MuesliWatchTheme.recordingStop
        }
        if isDisabled {
            return MuesliWatchTheme.surfacePrimary
        }
        return MuesliWatchTheme.brandBlue
    }

    private func primaryGlyphColor(isRecording: Bool, isDisabled: Bool) -> Color {
        if isRecording {
            return MuesliWatchTheme.textPrimary
        }
        if isDisabled {
            return MuesliWatchTheme.textTertiary
        }
        return MuesliWatchTheme.onAccent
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

    // MARK: - Compact 2-Pill Selectors

    private var kindSelector: some View {
        HStack(spacing: 6) {
            kindPill(title: "Quick Note", target: .quickDictation)
            kindPill(title: "Meeting", target: .meeting)
        }
    }

    private func kindPill(title: String, target: WatchCaptureKind) -> some View {
        let isSelected = kind == target
        return Button {
            kind = target
        } label: {
            Text(title)
                .font(MuesliWatchTheme.pill())
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .padding(.horizontal, 6)
                .foregroundStyle(
                    isSelected ? MuesliWatchTheme.textPrimary : MuesliWatchTheme.textSecondary
                )
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(
                            isSelected
                                ? MuesliWatchTheme.brandBlue.opacity(0.24)
                                : MuesliWatchTheme.backgroundRaised
                        )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(
                            isSelected ? MuesliWatchTheme.brandBlue : MuesliWatchTheme.surfaceBorder,
                            lineWidth: isSelected ? 1 : 0.5
                        )
                )
        }
        .buttonStyle(.plain)
    }

    private var microphoneSelector: some View {
        VStack(spacing: 4) {
            HStack(spacing: 6) {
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

            Text(idleStatusLineText)
                .font(MuesliWatchTheme.statusLine())
                .foregroundStyle(idleStatusLineColor)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(maxWidth: .infinity, alignment: .center)
        }
    }

    private var idleStatusLineText: String {
        if kind == .quickDictation,
           microphone == .watch,
           coordinator.isOnWatchTranscriberReady
        {
            return coordinator.canOfferRemoteMicrophone
                ? "TinyASR · iPhone ready"
                : "On-Watch TinyASR ready"
        }
        return coordinator.remoteMicrophoneStatusDescription
    }

    private var idleStatusLineColor: Color {
        if kind == .quickDictation,
           microphone == .watch,
           coordinator.isOnWatchTranscriberReady
        {
            return MuesliWatchTheme.syncGreen
        }
        return coordinator.canOfferRemoteMicrophone
            ? MuesliWatchTheme.syncGreen
            : MuesliWatchTheme.textTertiary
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
                    .font(.system(size: 10, weight: .semibold))
                Text(source.title)
                    .font(MuesliWatchTheme.pill())
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 5)
            .padding(.horizontal, 6)
            .foregroundStyle(
                !enabled
                    ? MuesliWatchTheme.textTertiary
                    : (isSelected ? MuesliWatchTheme.textPrimary : MuesliWatchTheme.textSecondary)
            )
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(
                        isSelected
                            ? MuesliWatchTheme.brandBlue.opacity(0.24)
                            : MuesliWatchTheme.backgroundRaised
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        isSelected ? MuesliWatchTheme.brandBlue : MuesliWatchTheme.surfaceBorder,
                        lineWidth: isSelected ? 1 : 0.5
                    )
            )
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1.0 : 0.52)
    }

    // MARK: - Active Recording Controls

    @ViewBuilder
    private func activeControls(for active: WatchCaptureCoordinator.ActiveRecording) -> some View {
        VStack(spacing: isCompactLiveTranscriptActive ? 3 : 5) {
            MuesliWatchWaveformView(
                mode: active.isRemoteIPhone
                    ? .breathing
                    : .live(levels: coordinator.waveformLevels),
                color: MuesliWatchTheme.brandBlue,
                isInterrupted: coordinator.isRecordingInterrupted
            )
            .frame(height: isCompactLiveTranscriptActive ? 18 : 26)
            .padding(.horizontal, 4)

            if isCompactLiveTranscriptActive {
                HStack(spacing: 6) {
                    TimelineView(.periodic(from: active.startedAt, by: 1)) { context in
                        Text(elapsedString(from: active.startedAt, to: context.date))
                            .font(MuesliWatchTheme.pill())
                            .foregroundStyle(MuesliWatchTheme.brandBlue)
                            .monospacedDigit()
                    }
                    Text("·")
                        .font(MuesliWatchTheme.pill())
                        .foregroundStyle(MuesliWatchTheme.textTertiary)
                    Image(systemName: active.isRemoteIPhone ? "iphone" : "applewatch")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(MuesliWatchTheme.textSecondary)
                    Text(active.kind == .meeting ? "Meeting" : "Quick Note")
                        .font(MuesliWatchTheme.statusLine())
                        .foregroundStyle(MuesliWatchTheme.textSecondary)
                        .lineLimit(1)
                }
            } else {
                TimelineView(.periodic(from: active.startedAt, by: 1)) { context in
                    Text(elapsedString(from: active.startedAt, to: context.date))
                        .font(MuesliWatchTheme.timer())
                        .foregroundStyle(MuesliWatchTheme.brandBlue)
                        .monospacedDigit()
                }

                HStack(spacing: 4) {
                    Image(systemName: active.isRemoteIPhone ? "iphone" : "applewatch")
                        .font(.system(size: 10, weight: .semibold))
                    Text(activeDeviceAndKindLabel(for: active))
                        .font(MuesliWatchTheme.pill())
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .foregroundStyle(MuesliWatchTheme.textPrimary)
            }

            if let hint = activeStatusHint(for: active) {
                Text(hint)
                    .font(MuesliWatchTheme.statusLine())
                    .foregroundStyle(
                        coordinator.isRecordingInterrupted
                            ? MuesliWatchTheme.destructive
                            : MuesliWatchTheme.textSecondary
                    )
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }

            if active.isRemoteIPhone {
                Button(role: .destructive) {
                    if active.kind == .meeting {
                        showCancelRemoteConfirmation = true
                    } else {
                        coordinator.cancelRemoteCapture()
                    }
                } label: {
                    Text("Cancel")
                        .font(MuesliWatchTheme.pill())
                }
                .buttonStyle(.bordered)
                .tint(MuesliWatchTheme.destructive)
                .padding(.top, 2)
            }
        }
    }

    private func liveTranscriptCard(_ transcript: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Image(systemName: "text.bubble")
                    .font(.system(size: 9, weight: .semibold))
                Text(coordinator.activeRecording != nil ? "Live" : "Transcript")
                    .font(MuesliWatchTheme.chip())
                Spacer()
                if coordinator.activeRecording == nil {
                    Button {
                        coordinator.dismissLiveTranscript()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(MuesliWatchTheme.textTertiary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .foregroundStyle(MuesliWatchTheme.brandBlue)

            Text(transcript)
                .font(MuesliWatchTheme.caption())
                .foregroundStyle(MuesliWatchTheme.textPrimary)
                .lineLimit(3)
                .truncationMode(.head)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentTransition(.identity)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .muesliWatchSurface(cornerRadius: MuesliWatchTheme.cornerSmall)
    }

    private func activeDeviceAndKindLabel(for active: WatchCaptureCoordinator.ActiveRecording) -> String {
        let mic = active.isRemoteIPhone ? "iPhone" : "Watch"
        let kindLabel = active.kind == .meeting ? "Meeting" : "Quick Note"
        return "\(mic) · \(kindLabel)"
    }

    private func activeStatusHint(for active: WatchCaptureCoordinator.ActiveRecording) -> String? {
        if coordinator.isRecordingInterrupted {
            return "Interrupted · resuming…"
        }
        if active.isRemoteIPhone {
            if coordinator.isRemoteStopQueued {
                return "Stop queued for iPhone…"
            }
            return active.kind == .meeting ? "Tap Stop to confirm" : nil
        }
        return active.kind == .meeting ? "Tap Stop to confirm" : nil
    }

    // MARK: - Additional Status & Banners

    private var hasAdditionalStatusContent: Bool {
        coordinator.isStartingRemoteCapture
            || coordinator.remoteFallbackBanner != nil
            || coordinator.statusBanner != nil
            || (coordinator.activeRecording == nil && coordinator.pendingCount > 0)
            || coordinator.permissionDenied
            || !coordinator.warnings.isEmpty
    }

    @ViewBuilder
    private var statusArea: some View {
        VStack(spacing: 6) {
            if coordinator.isStartingRemoteCapture {
                Text("Starting on iPhone…")
                    .font(MuesliWatchTheme.statusLine())
                    .foregroundStyle(MuesliWatchTheme.brandBlue)
                    .lineLimit(1)
            }

            if let fallback = coordinator.remoteFallbackBanner {
                VStack(spacing: 4) {
                    Label(fallback, systemImage: "exclamationmark.triangle.fill")
                        .font(MuesliWatchTheme.statusLine())
                        .foregroundStyle(MuesliWatchTheme.textPrimary)
                        .multilineTextAlignment(.center)
                    HStack(spacing: 6) {
                        if coordinator.isPhoneReachable, coordinator.activeRecording?.isRemoteIPhone == true {
                            Button("Retry Stop") {
                                coordinator.stopRemoteCapture()
                            }
                            .font(MuesliWatchTheme.font(size: 11, weight: .semibold, relativeTo: .caption2))
                            .buttonStyle(.bordered)
                            .tint(MuesliWatchTheme.brandBlue)
                        }
                        Button("Dismiss") {
                            coordinator.dismissRemoteFallbackState()
                        }
                        .font(MuesliWatchTheme.font(size: 11, weight: .semibold, relativeTo: .caption2))
                        .buttonStyle(.bordered)
                    }
                }
                .padding(8)
                .muesliWatchSurface(
                    cornerRadius: MuesliWatchTheme.cornerSmall,
                    tint: MuesliWatchTheme.destructive
                )
            }

            if let banner = coordinator.statusBanner {
                Text(banner)
                    .font(MuesliWatchTheme.statusLine())
                    .foregroundStyle(MuesliWatchTheme.textSecondary)
                    .multilineTextAlignment(.center)
            }

            if coordinator.activeRecording == nil, coordinator.pendingCount > 0 {
                Label(
                    "\(coordinator.pendingCount) waiting for iPhone",
                    systemImage: "iphone.radiowaves.left.and.right"
                )
                .font(MuesliWatchTheme.statusLine())
                .foregroundStyle(MuesliWatchTheme.textSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .muesliWatchSurface(
                    cornerRadius: MuesliWatchTheme.cornerSmall,
                    tint: MuesliWatchTheme.brandBlue
                )
            }

            if coordinator.permissionDenied {
                Text("Microphone access is off. Enable it in Settings.")
                    .font(MuesliWatchTheme.statusLine())
                    .foregroundStyle(MuesliWatchTheme.destructive)
                    .multilineTextAlignment(.center)
            }

            ForEach(coordinator.warnings, id: \.self) { warning in
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .font(MuesliWatchTheme.statusLine())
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
