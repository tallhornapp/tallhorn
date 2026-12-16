import AppKit
import SwiftUI

/// Kinds of values a data tool displays. Apps map their own type systems onto these
/// (Bison maps BSON types), so every grid, tree, editor and JSON view colors values identically.
nonisolated public enum ValueKind: String, CaseIterable, Sendable {
    case string, number, date, identifier, boolean, null, binary, object, array, other
}

/// Colors for `ValueKind`s in light, dark and increased-contrast appearances.
///
/// Every color meets WCAG AA (4.5:1) against the text background in its appearance, and the
/// increased-contrast variants meet AAA (7:1) — enforced by `ValueTypePaletteTests`.
/// Color is never the only signal: views also show the type name or an icon.
public enum ValueTypePalette {
    /// Background the palette is designed against (≈ `textBackgroundColor`).
    public static let lightBackground = RGB.white
    public static let darkBackground = RGB(hex: 0x1E1E1E)

    public static func rgb(for kind: ValueKind, dark: Bool, increasedContrast: Bool) -> RGB {
        let base = dark ? darkColor(kind) : lightColor(kind)
        guard increasedContrast else { return base }
        return base.mixed(with: dark ? .white : .black, fraction: 0.45)
    }

    /// Maps an appearance to the palette variant. Separate from `nsColor(for:)` so it can be tested:
    /// high-contrast appearances only exist when the user enables Increase Contrast.
    public static func variant(for appearanceName: NSAppearance.Name?) -> (dark: Bool, increasedContrast: Bool) {
        switch appearanceName {
        case .darkAqua?: (true, false)
        case .accessibilityHighContrastAqua?: (false, true)
        case .accessibilityHighContrastDarkAqua?: (true, true)
        default: (false, false)
        }
    }

    public static func nsColor(for kind: ValueKind) -> NSColor {
        NSColor(name: NSColor.Name("ValueTypePalette.\(kind.rawValue)")) { appearance in
            let match = appearance.bestMatch(from: [
                .aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua,
            ])
            let variant = variant(for: match)
            let rgb = rgb(for: kind, dark: variant.dark, increasedContrast: variant.increasedContrast)
            return NSColor(srgbRed: rgb.red, green: rgb.green, blue: rgb.blue, alpha: 1)
        }
    }

    public static func color(for kind: ValueKind) -> Color { Color(nsColor: nsColor(for: kind)) }

    private static func lightColor(_ kind: ValueKind) -> RGB {
        switch kind {
        case .string: RGB(hex: 0xC41A16)
        case .number: RGB(hex: 0x1C00CF)
        case .date: RGB(hex: 0x6C36A9)
        case .identifier: RGB(hex: 0x0B4F79)
        case .boolean: RGB(hex: 0x9B2393)
        case .null: RGB(hex: 0x6E6E73)
        case .binary: RGB(hex: 0x7A5A00)
        case .object: RGB(hex: 0x2F6A71)
        case .array: RGB(hex: 0x5B4B99)
        case .other: RGB(hex: 0x262626)
        }
    }

    private static func darkColor(_ kind: ValueKind) -> RGB {
        switch kind {
        case .string: RGB(hex: 0xFC6A5D)
        case .number: RGB(hex: 0xD0BF69)
        case .date: RGB(hex: 0xC49BF2)
        case .identifier: RGB(hex: 0x67B7A4)
        case .boolean: RGB(hex: 0xFF7AB2)
        case .null: RGB(hex: 0xA0A0A5)
        case .binary: RGB(hex: 0xE5C07B)
        case .object: RGB(hex: 0x6BDFFF)
        case .array: RGB(hex: 0xACF2E4)
        case .other: RGB(hex: 0xDFDFE0)
        }
    }
}
