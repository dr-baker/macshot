import Cocoa
import XCTest

@MainActor
final class HUDAppearanceTests: XCTestCase {
    func testMissingAndUnknownAppearanceFollowTheSystem() {
        for storedValue: String? in [nil, "sepia"] {
            withDefaults(["toolbarColorMode": storedValue]) {
                XCTAssertEqual(ToolbarLayout.colorMode, .system)
                XCTAssertEqual(ToolbarLayout.colorMode.appearance(system: NSAppearance(named: .aqua)).name, .aqua)
                XCTAssertEqual(ToolbarLayout.colorMode.appearance(system: NSAppearance(named: .darkAqua)).name, .darkAqua)
            }
        }
    }

    func testExplicitAppearanceOverridesSystemWithoutAnApplication() {
        XCTAssertEqual(ToolbarLayout.ColorMode.dark.appearance(system: NSAppearance(named: .aqua)).name, .darkAqua)
        XCTAssertEqual(ToolbarLayout.ColorMode.light.appearance(system: NSAppearance(named: .darkAqua)).name, .aqua)
        XCTAssertEqual(ToolbarLayout.ColorMode.dark.appearance(system: nil).name, .darkAqua)
        XCTAssertEqual(ToolbarLayout.ColorMode.light.appearance(system: nil).name, .aqua)
    }

    func testLightAndDarkUseTheSavedThemePalettes() throws {
        try withDefaults([
            "toolbarThemePreset": "sunset", "toolbarColorMode": nil, "toolbarUsesSystemAccent": false,
            "toolbarAccentColor": nil, "toolbarIconColor": nil, "toolbarBgColor": nil,
        ]) {
            let preset = try XCTUnwrap(ToolbarLayout.selectedThemePreset)
            for mode: ToolbarLayout.ColorMode in [.light, .dark] {
                ToolbarLayout.colorMode = mode
                let appearance = try XCTUnwrap(ToolbarLayout.appearance)
                let palette = preset.palette(for: appearance)
                XCTAssertEqual(ToolbarLayout.iconColor, palette.icon)
                XCTAssertEqual(ToolbarLayout.bgColor, palette.bg)
                XCTAssertEqual(ToolbarLayout.usesLightPalette, mode == .light)
            }
        }
    }
}
