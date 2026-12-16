import BisonDomain
import Foundation

/// User preferences (SPEC §4.8), stored in `UserDefaults` (UI preferences only — never data or secrets).
nonisolated public enum PreferenceKey {
    public static let pageSize = "documents.pageSize"
    public static let queryTimeLimitSeconds = "query.timeLimitSeconds"
    public static let dataFontSize = "data.fontSize"
    public static let defaultView = "documents.defaultView"
    /// Suggestions while typing in the query bar and the pipeline editor (on unless turned off).
    public static let autocomplete = "editor.autocomplete"
}

/// Defaults applied to new Documents views.
nonisolated public struct QueryDefaults: Sendable, Hashable {
    public static let pageSizes = [20, 50, 100, 500]
    public static let timeLimits = [10, 30, 60, 120, 300, 600]

    public var pageSize: Int
    public var timeLimitSeconds: Int
    /// How a collection's documents show when it's opened.
    public var viewMode: DocumentsViewMode

    public init(pageSize: Int = 50, timeLimitSeconds: Int = 60, viewMode: DocumentsViewMode = .table) {
        self.pageSize = pageSize
        self.timeLimitSeconds = timeLimitSeconds
        self.viewMode = viewMode
    }

    public var maxTimeMS: Int32 { Int32(clamping: timeLimitSeconds * 1_000) }

    /// Reads the saved values, falling back to the defaults for anything missing or invalid.
    public init(defaults: UserDefaults) {
        self.init()
        let page = defaults.integer(forKey: PreferenceKey.pageSize)
        if Self.pageSizes.contains(page) { pageSize = page }
        let seconds = defaults.integer(forKey: PreferenceKey.queryTimeLimitSeconds)
        if seconds > 0 { timeLimitSeconds = seconds }
        if let mode = defaults.string(forKey: PreferenceKey.defaultView).flatMap(DocumentsViewMode.init(rawValue:)) {
            viewMode = mode
        }
    }
}
