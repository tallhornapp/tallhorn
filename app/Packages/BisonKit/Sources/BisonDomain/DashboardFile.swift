import Foundation

/// Why a dashboard file can't be opened.
public struct DashboardFileError: Error, Hashable, Sendable {
    public enum Code: Hashable, Sendable {
        case notADashboard
        case newerVersion(Int)
        case invalid
    }

    public var code: Code
    public var message: String

    public init(_ code: Code, _ message: String) {
        self.code = code
        self.message = message
    }
}

/// The `.dashboard.json` file format (DSH-01).
///
/// Written for version control: pretty-printed with sorted keys, a trailing newline, no timestamps and stable widget
/// ids, so saving an unchanged dashboard rewrites the same bytes and a change is a small diff. Everything in it is
/// text (query text stays a string), so no BSON value goes through `Codable`. Files are shared, so reading is strict:
/// sizes are clamped, ids made unique, and anything unknown is refused with a message rather than guessed.
public enum DashboardFile {
    public static let format = "tallhorn.dashboard"
    public static let version = 1
    public static let fileExtension = "dashboard.json"
    /// Larger files aren't dashboards anyone wrote by hand or in Bison.
    public static let maxBytes = 1_048_576

    public static func encode(_ dashboard: Dashboard) -> Data {
        let file = File(
            format: format, version: version, title: dashboard.title, refresh: dashboard.refresh.rawValue,
            widgets: dashboard.widgets.map(Widget.init))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        // Encoding plain strings and numbers can't fail.
        var data = (try? encoder.encode(file)) ?? Data()
        data.append(0x0A)
        return data
    }

    public static func decode(_ data: Data) throws(DashboardFileError) -> Dashboard {
        guard data.count <= maxBytes else {
            throw DashboardFileError(
                .invalid,
                String(
                    localized: "dashboardFile.theFileIsToo", defaultValue: "The file is too large to be a dashboard."))
        }
        let header: Header
        do {
            header = try JSONDecoder().decode(Header.self, from: data)
        } catch {
            throw DashboardFileError(
                .notADashboard,
                String(localized: "dashboardFile.thisIsntABison", defaultValue: "This isn't a Tallhorn dashboard file.")
            )
        }
        guard header.format == format else {
            throw DashboardFileError(
                .notADashboard,
                String(localized: "dashboardFile.thisIsntABison", defaultValue: "This isn't a Tallhorn dashboard file.")
            )
        }
        guard header.version <= version else {
            throw DashboardFileError(
                .newerVersion(header.version),
                String(
                    localized: "dashboardFile.thisDashboardWasSaved",
                    defaultValue: "This dashboard was saved by a newer version of Tallhorn."))
        }
        let file: File
        do {
            file = try JSONDecoder().decode(File.self, from: data)
        } catch {
            throw DashboardFileError(.invalid, describe(error))
        }
        guard file.widgets.count <= Dashboard.maxWidgets else {
            throw DashboardFileError(
                .invalid,
                String(
                    localized: "dashboardFile.aDashboardCanHave",
                    defaultValue: "A dashboard can have at most \(Dashboard.maxWidgets) widgets."))
        }
        var seen = Set<String>()
        var widgets: [DashboardWidget] = []
        for (index, entry) in file.widgets.enumerated() {
            var widget = try entry.widget(at: index)
            if widget.id.isEmpty || !seen.insert(widget.id).inserted {
                widget.id = DashboardWidget.newID()
                seen.insert(widget.id)
            }
            widgets.append(widget)
        }
        return Dashboard(
            title: String(file.title.prefix(Dashboard.maxTitleLength)),
            refresh: Dashboard.Refresh(rawValue: file.refresh ?? 0) ?? .off, widgets: widgets)
    }

    /// A built widget's definition (DSH-08) as JSON, in the same shape as in the file (agents read and write it).
    public static func encodeBuild(_ query: ChartQuery) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(Build(query))) ?? Data("{}".utf8)
    }

    public static func decodeBuild(_ data: Data) throws(DashboardFileError) -> ChartQuery {
        let build: Build
        do {
            build = try JSONDecoder().decode(Build.self, from: data)
        } catch {
            throw DashboardFileError(.invalid, describe(error))
        }
        return try build.query(widget: 1)
    }

    /// The file name for a title: letters, digits, spaces, `-` and `_` kept; everything else dropped.
    public static func fileStem(for title: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " -_"))
        let kept = String(title.unicodeScalars.filter { allowed.contains($0) })
            .trimmingCharacters(in: .whitespaces)
        return kept.isEmpty
            ? String(localized: "dashboardFile.dashboard", defaultValue: "Dashboard") : String(kept.prefix(80))
    }

    private static func describe(_ error: any Error) -> String {
        if case DecodingError.keyNotFound(let key, let context) = error {
            return String(
                localized: "dashboardFile.theDashboardIsMissing",
                defaultValue: "The dashboard is missing “\(key.stringValue)” at \(path(context.codingPath)).")
        }
        if case DecodingError.typeMismatch(_, let context) = error {
            return String(
                localized: "dashboardFile.theDashboardHasAn",
                defaultValue: "The dashboard has an unexpected value at \(path(context.codingPath)).")
        }
        return String(localized: "dashboardFile.theDashboardFileIs", defaultValue: "The dashboard file is damaged.")
    }

    private static func path(_ codingPath: [any CodingKey]) -> String {
        codingPath.map { $0.intValue.map { "[\($0)]" } ?? ".\($0.stringValue)" }.joined()
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
    }

    // MARK: Wire types

    private struct Header: Decodable {
        var format: String
        var version: Int
    }

    private struct File: Codable {
        var format: String
        var version: Int
        var title: String
        var refresh: Int?
        var widgets: [Widget]
    }

    private struct Source: Codable {
        var connection: String
        var database: String
        var collection: String?
        var query: String
        var limit: Int?
        var build: Build?
    }

    /// A built widget's definition (`ChartQuery`), flat and readable in a diff.
    private struct Build: Codable {
        var filters: [Filter]?
        var dimension: Dimension?
        var series: Dimension?
        var measures: [Measure]?
        var fields: [String]?
        var sort: String?
        var limit: Int?
        var others: Bool?

        init(_ query: ChartQuery) {
            filters = query.filters.isEmpty ? nil : query.filters.map(Filter.init)
            dimension = query.dimension.map(Dimension.init)
            series = query.series.map(Dimension.init)
            measures = query.measures.isEmpty ? nil : query.measures.map(Measure.init)
            fields = query.fields.isEmpty ? nil : query.fields
            sort = query.sort.rawValue
            limit = query.limit
            others = query.showsOthers ? true : nil
        }

        func query(widget number: Int) throws(DashboardFileError) -> ChartQuery {
            var filters: [ChartFilter] = []
            for filter in self.filters ?? [] { filters.append(try filter.filter(widget: number)) }
            for field in fields ?? [] { try DashboardFile.checkName(field, widget: number) }
            return ChartQuery(
                filters: filters, dimension: try dimension?.dimension(widget: number),
                series: try series?.dimension(widget: number),
                measures: try (measures ?? []).map { measure throws(DashboardFileError) in
                    try measure.measure(widget: number)
                }, fields: fields ?? [], sort: sort.flatMap(ChartSort.init(rawValue:)) ?? .valueDescending,
                limit: limit.map { min(max($0, 1), DataSource.maxLimit) }, showsOthers: others ?? false)
        }
    }

    private struct Dimension: Codable {
        var field: String
        /// period, cyclic or number.
        var binning: String?
        /// The period (year…hour) or cycle (monthOfYear, dayOfWeek, hourOfDay).
        var unit: String?
        /// Number bin size.
        var size: Double?
        /// unwind, length or element.
        var array: String?
        var index: Int?

        init(_ dimension: ChartDimension) {
            field = dimension.field
            switch dimension.binning {
            case .none: break
            case .period(let period):
                binning = "period"
                unit = period.rawValue
            case .cyclic(let cycle):
                binning = "cyclic"
                unit = cycle.rawValue
            case .number(let step):
                binning = "number"
                size = step
            }
            switch dimension.array {
            case .none: break
            case .unwind: array = "unwind"
            case .length: array = "length"
            case .element(let position):
                array = "element"
                index = position
            }
        }

        func dimension(widget number: Int) throws(DashboardFileError) -> ChartDimension {
            let invalid = DashboardFileError(
                .invalid,
                String(
                    localized: "dashboardFile.widgetHasAGrouping",
                    defaultValue: "Widget \(number) has a grouping this Tallhorn doesn't know."))
            let bins: ChartBinning
            switch self.binning {
            case nil: bins = .none
            case "period":
                guard let period = unit.flatMap(DatePeriod.init(rawValue:)) else { throw invalid }
                bins = .period(period)
            case "cyclic":
                guard let cycle = unit.flatMap(DateCycle.init(rawValue:)) else { throw invalid }
                bins = .cyclic(cycle)
            case "number":
                guard let size, size > 0, size.isFinite else { throw invalid }
                bins = .number(min(size, ChartBinning.maxBinSize))
            default: throw invalid
            }
            let reduction: ArrayReduction
            switch array {
            case nil: reduction = .none
            case "unwind": reduction = .unwind
            case "length": reduction = .length
            // `$arrayElemAt` takes a 32-bit index.
            case "element": reduction = .element(Int(Int32(clamping: index ?? 0)))
            default: throw invalid
            }
            try DashboardFile.checkName(field, widget: number)
            return ChartDimension(field: field, binning: bins, array: reduction)
        }
    }

    private struct Measure: Codable {
        var field: String?
        var aggregate: String
        var label: String?

        init(_ measure: ChartMeasure) {
            field = measure.field
            aggregate = measure.aggregate.rawValue
            label = measure.label
        }

        func measure(widget number: Int) throws(DashboardFileError) -> ChartMeasure {
            guard let aggregate = ChartMeasure.Aggregate(rawValue: aggregate) else {
                throw DashboardFileError(
                    .invalid,
                    String(
                        localized: "dashboardFile.widgetHasAValue",
                        defaultValue: "Widget \(number) has a value this Tallhorn doesn't know: “\(aggregate)”.")
                )
            }
            for name in [field, label].compactMap({ $0 }) { try DashboardFile.checkName(name, widget: number) }
            return ChartMeasure(field: field, aggregate: aggregate, label: label)
        }
    }

    private struct Filter: Codable {
        var field: String
        /// oneOf, noneOf, between, last, exists or contains.
        var type: String
        var values: [String]?
        var min: String?
        var max: String?
        var amount: Int?
        var unit: String?
        var exists: Bool?
        var text: String?

        init(_ filter: ChartFilter) {
            field = filter.field
            switch filter.condition {
            case .oneOf(let list):
                type = "oneOf"
                values = list
            case .noneOf(let list):
                type = "noneOf"
                values = list
            case .between(let low, let high):
                type = "between"
                min = low
                max = high
            case .last(let count, let period):
                type = "last"
                amount = count
                unit = period.rawValue
            case .exists(let flag):
                type = "exists"
                exists = flag
            case .contains(let substring):
                type = "contains"
                text = substring
            }
        }

        func filter(widget number: Int) throws(DashboardFileError) -> ChartFilter {
            let condition: ChartFilter.Condition
            switch type {
            case "oneOf": condition = .oneOf(values ?? [])
            case "noneOf": condition = .noneOf(values ?? [])
            case "between": condition = .between(min: min, max: max)
            case "last" where unit.flatMap(DatePeriod.init(rawValue:)) != nil:
                condition = .last(
                    Swift.min(Swift.max(amount ?? 1, 1), ChartFilter.maxAmount),
                    unit.flatMap(DatePeriod.init(rawValue:)) ?? .day)
            case "exists": condition = .exists(exists ?? true)
            case "contains": condition = .contains(text ?? "")
            default:
                throw DashboardFileError(
                    .invalid,
                    String(
                        localized: "dashboardFile.widgetHasAFilter",
                        defaultValue: "Widget \(number) has a filter this Tallhorn doesn't know: “\(type)”."))
            }
            try DashboardFile.checkName(field, widget: number)
            return ChartFilter(field: field, condition: condition)
        }
    }

    /// Field names and labels become keys in the pipeline and its rows, and a key can't hold a NUL.
    private static func checkName(_ name: String, widget number: Int) throws(DashboardFileError) {
        guard name.utf8.contains(0) else { return }
        throw DashboardFileError(
            .invalid,
            String(
                localized: "dashboardFile.widgetHasAFieldName",
                defaultValue: "Widget \(number) has a field name that isn't valid."))
    }

    private struct Chart: Codable {
        var mark: String
        var x: String
        var y: String?
        var series: String?
    }

    private struct Table: Codable {
        var columns: [String]?
    }

    private struct Metric: Codable {
        var field: String?
        var unit: String?
    }

    /// One widget: `type` says which of `chart`/`table`/`metric`/`text` is set.
    private struct Widget: Codable {
        var id: String
        var title: String
        var type: String
        var width: Int?
        var height: String?
        var source: Source?
        var chart: Chart?
        var table: Table?
        var metric: Metric?
        var text: String?

        init(_ widget: DashboardWidget) {
            id = widget.id
            title = widget.title
            width = widget.width
            height = widget.height.rawValue
            source = widget.source.map {
                Source(
                    connection: $0.connection, database: $0.database, collection: $0.collection, query: $0.query,
                    limit: $0.limit, build: $0.chart.map(Build.init))
            }
            switch widget.kind {
            case .chart(let spec):
                type = "chart"
                chart = Chart(mark: spec.mark.rawValue, x: spec.x, y: spec.y, series: spec.series)
            case .table(let spec):
                type = "table"
                table = Table(columns: spec.columns)
            case .metric(let spec):
                type = "metric"
                metric = Metric(field: spec.field, unit: spec.unit)
            case .text(let markdown):
                type = "text"
                text = markdown
            }
        }

        func widget(at index: Int) throws(DashboardFileError) -> DashboardWidget {
            let number = index + 1
            func invalid(_ message: String) -> DashboardFileError { DashboardFileError(.invalid, message) }
            let kind: DashboardWidget.Kind
            switch type {
            case "chart":
                guard let chart, let mark = ChartSpec.Mark(rawValue: chart.mark) else {
                    throw invalid(
                        String(
                            localized: "dashboardFile.widgetHasNoValid",
                            defaultValue: "Widget \(number) has no valid chart settings."))
                }
                kind = .chart(ChartSpec(mark: mark, x: chart.x, y: chart.y, series: chart.series))
            case "table":
                kind = .table(TableSpec(columns: table?.columns ?? []))
            case "metric":
                kind = .metric(MetricSpec(field: metric?.field, unit: metric?.unit))
            case "text":
                kind = .text(text ?? "")
            default:
                throw invalid(
                    String(
                        localized: "dashboardFile.widgetHasAType",
                        defaultValue: "Widget \(number) has a type this Tallhorn doesn't know: “\(type)”."))
            }
            if case .text = kind {
            } else if source == nil {
                throw invalid(
                    String(
                        localized: "dashboardFile.widgetHasNoData", defaultValue: "Widget \(number) has no data source."
                    ))
            }
            let height = height.flatMap(DashboardWidget.Height.init(rawValue:)) ?? .medium
            return DashboardWidget(
                id: id, title: String(title.prefix(Dashboard.maxTitleLength)), kind: kind,
                source: try source.map { source throws(DashboardFileError) in
                    DataSource(
                        connection: source.connection, database: source.database, collection: source.collection,
                        query: source.query, limit: source.limit ?? DataSource.defaultLimit,
                        chart: try source.build?.query(widget: number))
                },
                width: width ?? 2, height: height)
        }
    }
}
