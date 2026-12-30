import SwiftUI

/// Live Watch audio waveform mirroring `MuesliInlineWaveformView` in muesli-ios.
///
/// - `.live(levels:)`: renders 20 rounded `Capsule()` bars in `brandBlue` driven
///   by a rolling ring buffer of normalized mic RMS levels (`0.0...1.0`).
/// - `.breathing`: calm low-rate breathing wave for remote iPhone Mic captures
///   where microphone samples stay on the paired iPhone.
/// - Always-On Display (`isLuminanceReduced`): freezes immediately into calm,
///   low-contrast resting bars with zero high-frequency animation or battery draw.
struct MuesliWatchWaveformView: View {
    enum Mode: Equatable {
        case live(levels: [Double])
        case breathing
    }

    static let defaultBarCount = 20

    let mode: Mode
    var color: Color = MuesliWatchTheme.brandBlue
    var isInterrupted: Bool = false
    var barCount: Int = defaultBarCount
    var spacing: CGFloat = 2.5

    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Subtle symmetric edge taper so rolling live levels preserve Muesli's
    /// rounded-pill silhouette across the Watch width.
    private static let edgeEnvelope: [CGFloat] = [
        0.52, 0.64, 0.76, 0.86, 0.93,
        0.97, 1.00, 1.00, 1.00, 1.00,
        1.00, 1.00, 1.00, 1.00, 0.97,
        0.93, 0.86, 0.76, 0.64, 0.52
    ]

    private static let restingPattern: [CGFloat] = [
        0.22, 0.30, 0.42, 0.36, 0.50,
        0.44, 0.60, 0.52, 0.66, 0.56,
        0.64, 0.50, 0.58, 0.44, 0.50,
        0.38, 0.42, 0.32, 0.26, 0.20
    ]

    var body: some View {
        Group {
            if isInterrupted {
                staticBars(
                    samples: Array(repeating: CGFloat(0.08), count: effectiveBarCount),
                    barColor: MuesliWatchTheme.textTertiary.opacity(0.45)
                )
            } else if isLuminanceReduced {
                // Always-On Display (wrist lowered): freeze calmly to preserve battery.
                staticBars(
                    samples: restingSamples(count: effectiveBarCount),
                    barColor: color.opacity(0.38)
                )
            } else {
                switch mode {
                case .live(let levels):
                    liveBars(levels: levels)
                case .breathing:
                    if reduceMotion {
                        staticBars(
                            samples: restingSamples(count: effectiveBarCount),
                            barColor: color.opacity(0.72)
                        )
                    } else {
                        TimelineView(.animation(minimumInterval: 1.0 / 12.0)) { timeline in
                            let elapsed = timeline.date.timeIntervalSinceReferenceDate
                            breathingBars(elapsed: elapsed)
                        }
                    }
                }
            }
        }
        .accessibilityHidden(true)
    }

    private var effectiveBarCount: Int {
        max(8, barCount)
    }

    private func liveBars(levels: [Double]) -> some View {
        let count = effectiveBarCount
        let samples = normalizedLiveSamples(from: levels, count: count)
        return GeometryReader { geometry in
            let barWidth = computedBarWidth(for: geometry.size.width, count: count)
            HStack(alignment: .center, spacing: spacing) {
                ForEach(0..<count, id: \.self) { index in
                    Capsule()
                        .fill(color.opacity(0.94))
                        .frame(
                            width: barWidth,
                            height: barHeight(sample: samples[index], maxHeight: geometry.size.height)
                        )
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .center)
            .animation(reduceMotion ? nil : .linear(duration: 0.08), value: samples)
        }
    }

    private func breathingBars(elapsed: TimeInterval) -> some View {
        let count = effectiveBarCount
        let samples: [CGFloat] = (0..<count).map { index in
            let pattern = Self.restingPattern[index % Self.restingPattern.count]
            let phase = CGFloat(elapsed) * 3.4 + CGFloat(index) * 0.45
            let wave = (sin(phase) + 1) * 0.20
            return min(0.86, max(0.14, 0.14 + wave + pattern * 0.44))
        }
        return GeometryReader { geometry in
            let barWidth = computedBarWidth(for: geometry.size.width, count: count)
            HStack(alignment: .center, spacing: spacing) {
                ForEach(0..<count, id: \.self) { index in
                    let phase = CGFloat(elapsed) * 3.4 + CGFloat(index) * 0.45
                    let alpha = Double(0.56 + (sin(phase) + 1) * 0.18)
                    Capsule()
                        .fill(color.opacity(alpha))
                        .frame(
                            width: barWidth,
                            height: barHeight(sample: samples[index], maxHeight: geometry.size.height)
                        )
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .center)
        }
    }

    private func staticBars(samples: [CGFloat], barColor: Color) -> some View {
        let count = samples.count
        return GeometryReader { geometry in
            let barWidth = computedBarWidth(for: geometry.size.width, count: count)
            HStack(alignment: .center, spacing: spacing) {
                ForEach(0..<count, id: \.self) { index in
                    Capsule()
                        .fill(barColor)
                        .frame(
                            width: barWidth,
                            height: barHeight(sample: samples[index], maxHeight: geometry.size.height)
                        )
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .center)
        }
    }

    private func computedBarWidth(for totalWidth: CGFloat, count: Int) -> CGFloat {
        let totalSpacing = spacing * CGFloat(max(count - 1, 0))
        return max(2.0, min(4.0, (totalWidth - totalSpacing) / CGFloat(max(count, 1))))
    }

    private func barHeight(sample: CGFloat, maxHeight: CGFloat) -> CGFloat {
        let minHeight: CGFloat = 3.0
        let ceiling = max(minHeight, maxHeight)
        return min(ceiling, max(minHeight, minHeight + (ceiling - minHeight) * sample))
    }

    private func normalizedLiveSamples(from levels: [Double], count: Int) -> [CGFloat] {
        let tail = levels.suffix(count)
        let paddingCount = max(0, count - tail.count)
        let padded = Array(repeating: 0.0, count: paddingCount) + tail

        return (0..<count).map { index in
            let raw = CGFloat(min(1.0, max(0.0, padded[index])))
            let shaped = raw > 0.01 ? pow(raw, 0.78) : 0.0
            let envelope = envelopeWeight(index: index, count: count)
            return min(1.0, max(0.06, 0.06 + shaped * 0.94 * envelope))
        }
    }

    private func restingSamples(count: Int) -> [CGFloat] {
        (0..<count).map { index in
            Self.restingPattern[index % Self.restingPattern.count] * 0.55
        }
    }

    private func envelopeWeight(index: Int, count: Int) -> CGFloat {
        guard count > 1 else { return 1.0 }
        let position = Double(index) / Double(count - 1) * Double(Self.edgeEnvelope.count - 1)
        let clamped = min(Self.edgeEnvelope.count - 1, max(0, Int(position.rounded())))
        return Self.edgeEnvelope[clamped]
    }
}
