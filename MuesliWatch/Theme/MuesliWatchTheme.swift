import SwiftUI

/// watchOS port of `Shared/MuesliTheme.swift` from muesli-ios.
///
/// watchOS renders dark-only, so the adaptive tokens resolve to their dark
/// values; token names, hex values, spacing, and corner radii are identical
/// to the iPhone theme so the Watch app reads as the same product.
enum MuesliWatchTheme {
    static let backgroundDeep = Color(hex: 0x111214)
    static let backgroundBase = Color(hex: 0x15171B)
    static let backgroundRaised = Color(hex: 0x1B1D22)
    static let backgroundHover = Color(hex: 0x252A32)

    static let surfacePrimary = Color(hex: 0x252934)
    static let surfaceSelected = Color(hex: 0x2A3243)
    static let surfaceBorder = Color.white.opacity(0.12)

    static let textPrimary = Color.white.opacity(0.92)
    static let textSecondary = Color.white.opacity(0.62)
    static let textTertiary = Color.white.opacity(0.40)

    static var accent: Color { color(for: selectedAccentTheme) }
    static var accentSubtle: Color { accent.opacity(0.14) }

    static let brandBlue = Color(hex: 0x69A1FF)
    static let brandBlueSubtle = Color(hex: 0x18253A)
    static let syncGreen = Color(hex: 0x34D8C3)
    static let syncGreenSubtle = Color(hex: 0x173633)

    static let recording = Color(hex: 0x69A1FF)
    static let transcribing = Color(hex: 0x6BA3F7)
    static let success = syncGreen
    static let destructive = Color(hex: 0xFF453A)
    static var destructiveSubtle: Color { destructive.opacity(0.16) }

    static func title3() -> Font { .system(.headline, design: .default, weight: .semibold) }
    static func headline() -> Font { .system(.callout, design: .default, weight: .semibold) }
    static func body() -> Font { .system(.subheadline, design: .default, weight: .regular) }
    static func transcript() -> Font { .system(.body, design: .default, weight: .regular) }
    static func callout() -> Font { .system(.footnote, design: .default, weight: .regular) }
    static func caption() -> Font { .system(.caption, design: .default, weight: .regular) }
    static func captionMedium() -> Font { .system(.caption, design: .default, weight: .medium) }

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

/// The Muesli material surface, equivalent to the pre-Liquid-Glass
/// `muesliGlassSurface` fallback in muesli-ios: material fill + tint wash +
/// hairline border + soft shadow.
extension View {
    func muesliWatchSurface(
        cornerRadius: CGFloat = MuesliWatchTheme.cornerMedium,
        tint: Color? = nil
    ) -> some View {
        modifier(MuesliWatchSurfaceModifier(cornerRadius: cornerRadius, tint: tint))
    }
}

private struct MuesliWatchSurfaceModifier: ViewModifier {
    let cornerRadius: CGFloat
    let tint: Color?

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background {
                shape.fill(.ultraThinMaterial)
                shape.fill(tintBackground)
            }
            .overlay(shape.strokeBorder(MuesliWatchTheme.surfaceBorder, lineWidth: 1))
            .shadow(color: Color.black.opacity(0.22), radius: 8, x: 0, y: 4)
    }

    private var tintBackground: Color {
        tint?.opacity(0.08) ?? MuesliWatchTheme.backgroundRaised.opacity(0.74)
    }
}
