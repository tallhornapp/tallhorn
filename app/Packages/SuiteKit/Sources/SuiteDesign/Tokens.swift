import SwiftUI

/// Spacing scale (4-pt grid). Prefer SwiftUI's defaults (`.padding()`, `Form`, `.scenePadding()`)
/// and reach for these only when a layout needs an explicit value.
public enum Spacing {
    public static let xxs: CGFloat = 2
    public static let xs: CGFloat = 4
    public static let s: CGFloat = 8
    public static let m: CGFloat = 12
    public static let l: CGFloat = 16
    public static let xl: CGFloat = 24
    public static let xxl: CGFloat = 32
    /// Standard margin between window edges and content.
    public static let windowMargin: CGFloat = 20
}

/// Corner radii, matching the system's: `field` for text areas and insets, `card` for grouped content tiles
/// (like widgets in Notification Center or cards in System Settings).
public enum Radius {
    public static let field: CGFloat = 6
    public static let card: CGFloat = 10
}

/// The user-adjustable size of data text (grid cells, trees, editors). macOS has no Dynamic
/// Type, so data views offer ⌘+ / ⌘− / ⌘0 zoom through this value instead.
public struct DataFontSize: Hashable, Sendable, Codable {
    public static let range: ClosedRange<CGFloat> = 9...24
    public static let `default` = DataFontSize(12)

    public let points: CGFloat

    public init(_ points: CGFloat) {
        self.points = min(max(points, Self.range.lowerBound), Self.range.upperBound)
    }

    public func zoomedIn() -> DataFontSize { DataFontSize(points + 1) }
    public func zoomedOut() -> DataFontSize { DataFontSize(points - 1) }
    public var canZoomIn: Bool { points < Self.range.upperBound }
    public var canZoomOut: Bool { points > Self.range.lowerBound }
}

public enum Typography {
    /// SF Mono for data, code and identifiers.
    public static func data(_ size: DataFontSize = .default, weight: Font.Weight = .regular) -> Font {
        .system(size: size.points, weight: weight, design: .monospaced)
    }

    /// AppKit counterpart of `data(_:weight:)` for NSTableView/NSOutlineView/TextKit views.
    public static func dataNSFont(_ size: DataFontSize = .default, weight: NSFont.Weight = .regular) -> NSFont {
        .monospacedSystemFont(ofSize: size.points, weight: weight)
    }

    /// A single big number (a dashboard's Number widget), digits of even width.
    public static let metric = Font.system(size: 44, weight: .semibold).monospacedDigit()
    /// A symbol unit after `metric` (%, ‰, °): smaller, set `metricSymbolRaise` up so its top meets the digits'.
    public static let metricSymbol = Font.system(size: 26, weight: .semibold)
    public static let metricSymbolRaise: CGFloat = 12
    /// A word unit after `metric` ("orders", "ms"): smaller, on the baseline.
    public static let metricWord = Font.system(size: 20, weight: .medium)
}
