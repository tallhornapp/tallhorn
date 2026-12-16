import Foundation

/// A dashboard (DSH-01): a titled grid of widgets, each showing the result of one read-only query. Dashboards are
/// shareable files, so nothing here is specific to one Mac: widgets name a connection by alias (DSH-02), never by a
/// local id, URI or credential.
public struct Dashboard: Hashable, Sendable {
    /// How often a visible dashboard re-runs its widgets.
    public enum Refresh: Int, CaseIterable, Hashable, Sendable {
        case off = 0
        case oneMinute = 60
        case fiveMinutes = 300
        case fifteenMinutes = 900

        public var interval: Duration? { self == .off ? nil : .seconds(rawValue) }
    }

    public static let maxWidgets = 50
    public static let maxTitleLength = 200

    public var title: String
    public var refresh: Refresh
    public var widgets: [DashboardWidget]

    public init(title: String, refresh: Refresh = .off, widgets: [DashboardWidget] = []) {
        self.title = title
        self.refresh = refresh
        self.widgets = widgets
    }

    /// Connection aliases used by the widgets, in first-use order.
    public var aliases: [String] {
        var seen = Set<String>()
        return widgets.compactMap(\.source?.connection).filter { seen.insert($0).inserted }
    }
}

public struct DashboardWidget: Identifiable, Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        case chart(ChartSpec)
        case table(TableSpec)
        case metric(MetricSpec)
        /// Markdown notes; runs nothing.
        case text(String)
    }

    public enum Height: String, CaseIterable, Hashable, Sendable {
        case small, medium, large
    }

    /// Widths are columns of a 4-column grid.
    public static let columns = 4
    public static let widths = 1...columns

    /// Stable within its dashboard, so file diffs track widgets rather than positions.
    public var id: String
    public var title: String
    public var kind: Kind
    /// Where the data comes from; nil for text widgets.
    public var source: DataSource?
    public var width: Int
    public var height: Height

    public init(
        id: String = DashboardWidget.newID(), title: String, kind: Kind, source: DataSource?, width: Int = 2,
        height: Height = .medium
    ) {
        self.id = id
        self.title = title
        self.kind = kind
        self.source = source
        self.width = min(max(width, Self.widths.lowerBound), Self.widths.upperBound)
        self.height = height
    }

    /// Short, random and readable in a diff.
    public static func newID() -> String {
        String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
    }

    /// Whether the widget runs a query (everything but text).
    public var runsQuery: Bool {
        if case .text = kind { return false }
        return source != nil
    }
}

/// Where a widget's data comes from: a connection alias, a database, an optional default collection and a Query
/// Builder statement (QRY-09).
public struct DataSource: Hashable, Sendable {
    /// Rows a widget reads at most (charts and tables); counts and metrics read one.
    public static let maxLimit = 1_000
    public static let defaultLimit = 200

    /// Resolved to a local connection by `DashboardBindings` (DSH-02).
    public var connection: String
    public var database: String
    public var collection: String?
    /// Query Builder text. For built widgets (`chart` set) it's the generated pipeline, kept for people and tools
    /// reading the file; `chart` is what runs.
    public var query: String
    public var limit: Int
    /// Built in the widget builder (DSH-08) rather than typed; nil for typed queries.
    public var chart: ChartQuery?

    public init(
        connection: String, database: String, collection: String? = nil, query: String,
        limit: Int = DataSource.defaultLimit, chart: ChartQuery? = nil
    ) {
        self.connection = connection
        self.database = database
        self.collection = collection
        self.query = query
        self.limit = min(max(limit, 1), Self.maxLimit)
        self.chart = chart
    }
}

public struct ChartSpec: Hashable, Sendable {
    public enum Mark: String, CaseIterable, Hashable, Sendable {
        /// `heatmap` colors cells by value: `x` across, `series` down.
        case bar, line, area, point, pie, heatmap
    }

    public var mark: Mark
    /// Field path for the category or time axis (pie: the slice label).
    public var x: String
    /// Field path for the value; nil counts the rows per `x`.
    public var y: String?
    /// Optional field path that splits the values into series (not used by pie).
    public var series: String?

    public init(mark: Mark, x: String, y: String? = nil, series: String? = nil) {
        self.mark = mark
        self.x = x
        self.y = y
        self.series = series
    }
}

public struct TableSpec: Hashable, Sendable {
    /// Field paths to show, in order; empty shows every field.
    public var columns: [String]

    public init(columns: [String] = []) { self.columns = columns }
}

public struct MetricSpec: Hashable, Sendable {
    /// Field path of the value in the first row; nil uses a count's result or the first row's first number.
    public var field: String?
    /// Shown after the value ("orders", "ms").
    public var unit: String?

    public init(field: String? = nil, unit: String? = nil) {
        self.field = field
        self.unit = unit
    }
}

/// Packs widgets into rows of `DashboardWidget.columns`, in order, starting a new row when the next one doesn't fit.
public enum DashboardLayout {
    public static func rows(_ widgets: [DashboardWidget], columns: Int = DashboardWidget.columns)
        -> [[DashboardWidget]]
    {
        var rows: [[DashboardWidget]] = []
        var used = 0
        for widget in widgets {
            let width = min(widget.width, columns)
            if rows.isEmpty || used + width > columns {
                rows.append([widget])
                used = width
            } else {
                rows[rows.count - 1].append(widget)
                used += width
            }
        }
        return rows
    }
}
