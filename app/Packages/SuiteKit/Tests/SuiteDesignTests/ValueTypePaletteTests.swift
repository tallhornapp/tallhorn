import AppKit
import SuiteDesign
import Testing

@Test("contrast math matches WCAG reference values")
func contrastReference() {
    #expect(abs(RGB.black.contrastRatio(against: .white) - 21) < 0.01)
    #expect(abs(RGB.white.contrastRatio(against: .white) - 1) < 0.0001)
    // #767676 on white is the classic 4.54:1 AA boundary.
    #expect(abs(RGB(hex: 0x767676).contrastRatio(against: .white) - 4.54) < 0.01)
}

@Test("mixing blends linearly and clamps the fraction")
func mixing() {
    #expect(RGB.black.mixed(with: .white, fraction: 0.5) == RGB(red: 0.5, green: 0.5, blue: 0.5))
    #expect(RGB.black.mixed(with: .white, fraction: 2) == .white)
    #expect(RGB.white.mixed(with: .black, fraction: -1) == .white)
}

@Test("every value color meets AA (4.5:1) on its background", arguments: ValueKind.allCases, [false, true])
func paletteMeetsAA(kind: ValueKind, dark: Bool) {
    let background = dark ? ValueTypePalette.darkBackground : ValueTypePalette.lightBackground
    let color = ValueTypePalette.rgb(for: kind, dark: dark, increasedContrast: false)
    #expect(color.contrastRatio(against: background) >= 4.5, "\(kind) dark=\(dark)")
}

@Test("increased-contrast variants meet AAA (7:1)", arguments: ValueKind.allCases, [false, true])
func paletteMeetsAAAInIncreasedContrast(kind: ValueKind, dark: Bool) {
    let background = dark ? ValueTypePalette.darkBackground : ValueTypePalette.lightBackground
    let color = ValueTypePalette.rgb(for: kind, dark: dark, increasedContrast: true)
    #expect(color.contrastRatio(against: background) >= 7, "\(kind) dark=\(dark)")
}

@Test("kinds are visually distinct within an appearance", arguments: [false, true])
func paletteDistinct(dark: Bool) {
    let colors = ValueKind.allCases.map { ValueTypePalette.rgb(for: $0, dark: dark, increasedContrast: false) }
    #expect(Set(colors).count == ValueKind.allCases.count)
}

@Test("appearance names map to palette variants")
func variantMapping() {
    #expect(ValueTypePalette.variant(for: .aqua) == (false, false))
    #expect(ValueTypePalette.variant(for: .darkAqua) == (true, false))
    #expect(ValueTypePalette.variant(for: .accessibilityHighContrastAqua) == (false, true))
    #expect(ValueTypePalette.variant(for: .accessibilityHighContrastDarkAqua) == (true, true))
    #expect(ValueTypePalette.variant(for: nil) == (false, false))
}

@Test("dynamic NSColor resolves to the light or dark variant with the current appearance")
@MainActor
func dynamicColorResolution() throws {
    for (name, dark) in [(NSAppearance.Name.aqua, false), (.darkAqua, true)] {
        let appearance = try #require(NSAppearance(named: name))
        var resolved = NSColor.clear
        appearance.performAsCurrentDrawingAppearance {
            resolved = ValueTypePalette.nsColor(for: .string).usingColorSpace(.sRGB) ?? .clear
        }
        let expected = ValueTypePalette.rgb(for: .string, dark: dark, increasedContrast: false)
        #expect(abs(resolved.redComponent - expected.red) < 0.01, "\(name.rawValue)")
        #expect(abs(resolved.greenComponent - expected.green) < 0.01)
        #expect(abs(resolved.blueComponent - expected.blue) < 0.01)
    }
    _ = ValueTypePalette.color(for: .number)
}
