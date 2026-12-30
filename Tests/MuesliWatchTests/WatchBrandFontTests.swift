import UIKit
import XCTest
@testable import Muesli

final class WatchBrandFontTests: XCTestCase {
    @MainActor
    func testBundledNunitoSansFacesLoadInWatchHostBundle() throws {
        for face in ["Regular", "Medium", "SemiBold", "Bold"] {
            let name = "NunitoSans-\(face)"
            XCTAssertNotNil(
                Bundle.main.url(forResource: name, withExtension: "ttf"),
                "Expected bundled font resource \(name).ttf in Watch app bundle"
            )
            let font = try XCTUnwrap(
                UIFont(name: name, size: 14),
                "Expected UIFont \(name) to be registered via UIAppFonts"
            )
            XCTAssertEqual(font.fontName, name)
        }
    }

    func testDarkAccentContrastWithOnAccentInk() {
        func luminance(_ hex: Int) -> Double {
            let values = [16, 8, 0].map { shift -> Double in
                let c = Double((hex >> shift) & 255) / 255.0
                return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
            }
            return values[0] * 0.2126 + values[1] * 0.7152 + values[2] * 0.0722
        }

        let onAccentHex = 0x0B0C0E
        for fillHex in [0x69A1FF] + MuesliWatchAccentTheme.allCases.map(\.darkHex) {
            let a = luminance(fillHex)
            let b = luminance(onAccentHex)
            let ratio = (max(a, b) + 0.05) / (min(a, b) + 0.05)
            XCTAssertGreaterThanOrEqual(ratio, 4.5, String(format: "hex 0x%06X", fillHex))
        }
    }
}
