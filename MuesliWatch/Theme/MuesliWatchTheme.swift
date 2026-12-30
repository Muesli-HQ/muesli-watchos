import SwiftUI

/// watchOS counterpart of `Shared/MuesliTheme.swift` from muesli-ios (Dec 2026).
///
/// watchOS renders dark-only, so every color token matches the exact dark-mode
/// hex and alpha values of `MuesliTheme`, and every text role uses the bundled
/// `Nunito Sans` family registered via `UIAppFonts`.
enum MuesliWatchTheme {
    static let backgroundDeep = Color(hex: 0x0B0C0E)
    static let backgroundBase = Color(hex: 0x161719)
    static let backgroundRaised = Color(hex: 0x1E2023)
    static let backgroundHover = Color(hex: 0x252A32)

    static let surfacePrimary = Color(hex: 0x25272B)
    static let surfaceSelected = Color(hex: 0x2A3243)
    static let surfaceBorder = Color.white.opacity(0.12)

    static let textPrimary = Color.white.opacity(0.92)
    static let textSecondary = Color.white.opacity(0.72)
    static let textTertiary = Color.white.opacity(0.55)

    static var accent: Color { color(for: selectedAccentTheme) }
    static var accentSubtle: Color { accent.opacity(0.14) }
    static let onAccent = Color(hex: 0x0B0C0E)

    static let brandBlue = Color(hex: 0x69A1FF)
    static let brandBlueSubtle = Color(hex: 0x18253A)
    static let syncGreen = Color(hex: 0x34D8C3)
    static let syncGreenSubtle = Color(hex: 0x173633)

    static let recording = Color(hex: 0x69A1FF)
    static let transcribing = Color(hex: 0x6BA3F7)
    static let success = syncGreen
    static let recordingStop = Color(hex: 0x19704F)
    static let destructive = Color(hex: 0xFF453A)
    static var destructiveSubtle: Color { destructive.opacity(0.16) }

    // MARK: - Typography (Nunito Sans)

    static func font(
        size: CGFloat,
        weight: Font.Weight = .regular,
        relativeTo style: Font.TextStyle = .body
    ) -> Font {
        let face: String
        switch weight {
        case .bold, .heavy, .black: face = "Bold"
        case .semibold: face = "SemiBold"
        case .medium: face = "Medium"
        default: face = "Regular"
        }
        return .custom("NunitoSans-\(face)", size: size, relativeTo: style)
    }

    static func title3() -> Font { font(size: 16, weight: .semibold, relativeTo: .headline) }
    static func headline() -> Font { font(size: 14, weight: .semibold, relativeTo: .callout) }
    static func body() -> Font { font(size: 14, relativeTo: .body) }
    static func transcript() -> Font { font(size: 13, relativeTo: .body) }
    static func callout() -> Font { font(size: 13, relativeTo: .subheadline) }
    static func caption() -> Font { font(size: 12, relativeTo: .footnote) }
    static func captionMedium() -> Font { font(size: 12, weight: .medium, relativeTo: .footnote) }

    // Compact watchOS roles
    static func timer() -> Font { font(size: 18, weight: .semibold, relativeTo: .title3) }
    static func pill() -> Font { font(size: 12, weight: .semibold, relativeTo: .caption2) }
    static func statusLine() -> Font { font(size: 11, weight: .medium, relativeTo: .caption2) }
    static func chip() -> Font { font(size: 10, weight: .semibold, relativeTo: .caption2) }

    static let spacing4: CGFloat = 4
    static let spacing8: CGFloat = 8
    static let spacing12: CGFloat = 12
    static let spacing16: CGFloat = 16
    static let spacing20: CGFloat = 20
    static let spacing24: CGFloat = 24
    static let spacing32: CGFloat = 32

    static let cornerSmall: CGFloat = 8
    static let cornerMedium: CGFloat = 12
    static let cornerLarge: CGFloat = 16
    static let cornerXL: CGFloat = 22

    static func color(for accent: MuesliWatchAccentTheme) -> Color {
        Color(hex: accent.darkHex)
    }

    private static var selectedAccentTheme: MuesliWatchAccentTheme {
        MuesliWatchAccentTheme.resolved(
            rawValue: UserDefaults.standard.string(forKey: "muesli.appearance.accent") ?? ""
        )
    }
}

/// Port of `MuesliAccentTheme` (dark hexes only — watchOS is dark-only).
enum MuesliWatchAccentTheme: String, CaseIterable, Identifiable {
    case blue
    case green
    case slate

    var id: String { rawValue }

    static func resolved(rawValue: String) -> MuesliWatchAccentTheme {
        if let theme = MuesliWatchAccentTheme(rawValue: rawValue) {
            return theme
        }
        switch rawValue {
        case "orange":
            return .green
        case "purple", "pink":
            return .slate
        default:
            return .blue
        }
    }

    var darkHex: Int {
        switch self {
        case .blue:
            0x6BA3F7
        case .green:
            0x34D399
        case .slate:
            0xCBD5E1
        }
    }
}

extension Color {
    init(hex: Int) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255.0,
            green: Double((hex >> 8) & 0xFF) / 255.0,
            blue: Double(hex & 0xFF) / 255.0
        )
    }
}

/// Content cards stay opaque (`backgroundRaised` + `0.5pt` hairline border)
/// so text contrast never depends on what scrolls behind them, matching iOS
/// `MuesliGlassSurfaceModifier`. Floating hero controls use
/// `muesliWatchProminentGlass` for Liquid Glass on watchOS 26+.
extension View {
    func muesliWatchSurface(
        cornerRadius: CGFloat = MuesliWatchTheme.cornerMedium,
        tint: Color? = nil
    ) -> some View {
        modifier(MuesliWatchSurfaceModifier(cornerRadius: cornerRadius, tint: tint))
    }

    func muesliWatchProminentGlass<S: Shape>(
        _ shape: S,
        tint: Color
    ) -> some View {
        modifier(MuesliWatchProminentGlassModifier(shape: shape, tint: tint))
    }
}

private struct MuesliWatchSurfaceModifier: ViewModifier {
    let cornerRadius: CGFloat
    let tint: Color?

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background(MuesliWatchTheme.backgroundRaised, in: shape)
            .overlay(shape.strokeBorder(MuesliWatchTheme.surfaceBorder, lineWidth: 0.5))
    }
}

private struct MuesliWatchProminentGlassModifier<S: Shape>: ViewModifier {
    let shape: S
    let tint: Color

    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(watchOS 26.0, *) {
            content.glassEffect(.regular.tint(tint).interactive(), in: shape)
        } else {
            content.background(tint, in: shape)
        }
        #else
        content.background(tint, in: shape)
        #endif
    }
}
