import SwiftUI
import XCTest

final class InstrumentThemeTests: XCTestCase {
    private func withLibrary(_ operation: (ThemeLibrary, UserDefaults) throws -> Void) throws {
        let suite = "Keyframe.ThemeTest.\(UUID().uuidString)"
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        try operation(ThemeLibrary(defaults: store), store)
    }

    func testThemeAndModeSurviveRelaunchWithoutWritingToTheShow() throws {
        try withLibrary { library, defaults in
            XCTAssertEqual(library.selected.id, "studio")
            XCTAssertEqual(library.mode, .automatic)
            XCTAssertTrue(library.stage.isDarkMode)
            XCTAssertFalse(library.setup.isDarkMode)
            defaults.set(true, forKey: "keyframe.isDarkMode")
            defaults.set(0.61, forKey: "masterVolume")
            for theme in InstrumentTheme.factory {
                for mode in ThemeLibrary.Mode.allCases {
                    library.mode = mode
                    library.select(theme.id)
                    let reopened = ThemeLibrary(defaults: defaults)
                    XCTAssertEqual(reopened.selected, theme)
                    XCTAssertEqual(reopened.mode, mode)
                    XCTAssertEqual(reopened.stage.isDarkMode, mode != .light)
                    XCTAssertEqual(reopened.setup.isDarkMode, mode == .dark)
                    XCTAssertTrue(defaults.bool(forKey: "keyframe.isDarkMode"))
                    XCTAssertEqual(defaults.double(forKey: "masterVolume"), 0.61)
                }
            }
        }
    }

    func testThemeIDsAreUniqueAndUnknownChoicesFallBackSafely() throws {
        let themes = InstrumentTheme.factory
        XCTAssertEqual(themes.first, .studio)
        XCTAssertEqual(Set(themes.map(\.id)).count, themes.count)
        XCTAssertEqual(Set(themes.map(\.name)).count, themes.count)
        for theme in themes {
            XCTAssertFalse(theme.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            XCTAssertFalse(theme.id.isEmpty, theme.name)
            XCTAssertTrue(theme.id.allSatisfy { $0.isLowercase || $0.isNumber || $0 == "-" })
        }
        try withLibrary { library, defaults in
            library.select("tape")
            library.select("missing")
            XCTAssertEqual(library.selected.id, "tape")
            defaults.set("retired", forKey: "keyframe.theme")
            defaults.set(999, forKey: "keyframe.displayMode")
            let restored = ThemeLibrary(defaults: defaults)
            XCTAssertEqual(restored.selected, .studio)
            XCTAssertEqual(restored.mode, .automatic)
        }
    }

    func testEveryThemeHasReadableTextAndControlStates() {
        // Measure the actual SwiftUI colors after resolution, independently of
        // the conversion and contrast helpers used to author the theme.
        for theme in ThemeLibrary.themes {
            for palette in [theme.light, theme.dark] {
                let kind = theme.source.id + (palette.isDarkMode ? " dark" : " light")
                var environment = EnvironmentValues()
                environment.colorScheme = palette.scheme
                var weakest: Float = 99
                var count = 0
                func luma(_ color: Color) -> Float {
                    let value = color.resolve(in: environment)
                    XCTAssertEqual(value.opacity, 1)
                    return 0.2126 * value.linearRed + 0.7152 * value.linearGreen + 0.0722 * value.linearBlue
                }
                func check(_ role: String, _ ink: Color, _ surface: Color, minimum: Float = 4.5) {
                    let a = luma(ink), b = luma(surface)
                    let ratio = (max(a, b) + 0.05) / (min(a, b) + 0.05)
                    XCTAssertGreaterThanOrEqual(ratio, minimum, "\(kind) · \(role) on \(surface)")
                    if minimum == 4.5 { weakest = min(weakest, ratio) }
                    count += 1
                }
                let surfaces = [palette.windowBackground, palette.sectionBackground, palette.controlBackground,
                                palette.field, palette.idlePad]
                for surface in surfaces {
                    check("Primary", palette.primaryText, surface)
                    check("Secondary", palette.secondaryText, surface)
                    check("Detail", palette.detailText, surface)
                    check("Accent", palette.accentInk, surface)
                    check("Ready", palette.success, surface)
                    check("Warning", palette.warning, surface)
                    check("Error", palette.error, surface)
                    check("Input", palette.input, surface)
                    check("Fader", palette.cap, surface, minimum: 3)
                    check("Meter", palette.level, surface, minimum: 3)
                }
                check("Accent key", palette.accentText, palette.accent)
                check("Selected pad", palette.padText, palette.selectedPad)
                check("Mute and Panic", palette.alarmText, palette.alarm)
                check("Disabled", palette.secondaryText, palette.disabledFill)
                check("Reset", palette.error, palette.destructiveFill)
                check("Current section", palette.primaryText, palette.rowHighlight)
                check("Current details", palette.secondaryText, palette.rowHighlight)
                check("Current trigger", palette.accentInk, palette.rowHighlight)
                check("Fader line", palette.capLine, palette.cap)
                check("Instrument fill", palette.railFill, palette.rail)
                check("Audio fill", palette.inputFill, palette.rail)
                check("Master fill", palette.signalFill, palette.rail)
                check("Locked fill", palette.lockedFill, palette.rail)
                check("Locked fader", palette.windowBackground, palette.secondaryText)
                print("Theme contrast · \(kind) · \(count) pairings · minimum text \(weakest)")
            }
        }
    }

    func testExtremeColorChoicesKeepTheKeysAndLabelsLegible() {
        for hue in stride(from: 0.0, to: 360, by: 30) {
            for lightness in [0.0, 0.4, 0.67, 1.0] {
                let pigment = ThemeColor(lightness, 0.42, hue)
                for channel in [pigment.red, pigment.green, pigment.blue] {
                    XCTAssertTrue((0...1).contains(channel))
                }
                let black = ThemeColor(0.18, 0.01, hue)
                let white = ThemeColor(0.97, 0.01, hue)
                XCTAssertGreaterThanOrEqual(pigment.label(dark: black, light: white).contrast(with: pigment), 4.5)
                for surface in [black, white] {
                    XCTAssertGreaterThanOrEqual(pigment.readable(on: surface).contrast(with: surface), 4.5)
                }
            }
        }
    }
}
