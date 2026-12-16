import BisonDomain
import Foundation

/// The widget editor's form (DSH-06, DSH-08): every field as text, so switching the type keeps what was typed, and
/// validation before anything is saved. A widget is either built (`isBuilt`: the visual builder's `chart`) or
/// typed (`query`).
public struct WidgetDraft: Identifiable, Hashable, Sendable {
    public enum Kind: String, CaseIterable, Hashable, Sendable {
        case chart, table, metric, text

        public var title: String {
            switch self {
            case .chart: String(localized: "widgetDraft.chart", defaultValue: "Chart")
            case .table: String(localized: "widgetDraft.table", defaultValue: "Table")
            case .metric: String(localized: "widgetDraft.number", defaultValue: "Number")
            case .text: String(localized: "widgetDraft.text", defaultValue: "Text")
            }
        }
    }

    public static let limits = [20, 50, 100, 200, 500, 1_000]

    public let id: String
    public let isNew: Bool
    public var title: String
    public var kind: Kind
    /// A connection alias (the name of a local connection, when chosen in the editor).
    public var connection: String
    public var database: String
    public var collection: String
    public var query: String
    public var limit: Int
    public var mark: ChartSpec.Mark
    public var x: String
    public var y: String
    public var series: String
    /// Comma-separated field paths.
    public var columns: String
    public var field: String
    public var unit: String
    public var text: String
    public var width: Int
    public var height: DashboardWidget.Height
    /// Built visually (DSH-08) rather than typed as a query.
    public var isBuilt: Bool
    /// The builder's definition; used when `isBuilt`.
    public var chart: ChartQuery
    /// The query Bison last wrote from the build (Build → Query), to tell it from a query the user typed.
    public private(set) var generatedQuery: String?

    /// A new widget; `connection`/`database`/`collection` start from the dashboard's most recent widget.
    public init(after last: DashboardWidget? = nil) {
        self.init(id: DashboardWidget.newID(), isNew: true)
        connection = last?.source?.connection ?? ""
        database = last?.source?.database ?? ""
        collection = last?.source?.collection ?? ""
    }

    public init(editing widget: DashboardWidget) {
        self.init(id: widget.id, isNew: false)
        title = widget.title
        width = widget.width
        height = widget.height
        if let source = widget.source {
            connection = source.connection
            database = source.database
            collection = source.collection ?? ""
            query = source.query
            limit = source.limit
            isBuilt = source.chart != nil
            chart = source.chart ?? ChartQuery()
            // A built widget's query text (older files have one) was generated, not typed.
            if isBuilt { generatedQuery = query }
        }
        switch widget.kind {
        case .chart(let spec):
            kind = .chart
            mark = spec.mark
            x = spec.x
            y = spec.y ?? ""
            series = spec.series ?? ""
        case .table(let spec):
            kind = .table
            columns = spec.columns.joined(separator: ", ")
        case .metric(let spec):
            kind = .metric
            field = spec.field ?? ""
            unit = spec.unit ?? ""
        case .text(let markdown):
            kind = .text
            text = markdown
        }
    }

    private init(id: String, isNew: Bool) {
        self.id = id
        self.isNew = isNew
        title = ""
        kind = .chart
        connection = ""
        database = ""
        collection = ""
        query = ""
        limit = DataSource.defaultLimit
        mark = .bar
        x = ""
        y = ""
        series = ""
        columns = ""
        field = ""
        unit = ""
        text = ""
        width = 2
        height = .medium
        isBuilt = isNew
        chart = ChartQuery()
    }

    /// What's missing or wrong, in the order the form shows fields; nil when the widget can be saved.
    public var problem: String? {
        if trimmed(title).isEmpty {
            return String(localized: "widgetDraft.giveTheWidgetA", defaultValue: "Give the widget a title.")
        }
        guard kind != .text else { return nil }
        if trimmed(connection).isEmpty {
            return String(localized: "widgetDraft.chooseAConnection", defaultValue: "Choose a connection.")
        }
        if trimmed(database).isEmpty {
            return isBuilt
                ? String(localized: "widgetDraft.chooseADatabase", defaultValue: "Choose a database.")
                : String(localized: "widgetDraft.enterADatabase", defaultValue: "Enter a database.")
        }
        return isBuilt ? builtProblem : typedProblem
    }

    private var typedProblem: String? {
        if trimmed(query).isEmpty {
            return String(localized: "widgetDraft.writeAQuery", defaultValue: "Write a query.")
        }
        do throws(QueryStatementError) {
            let statement = try QueryStatementParser.parse(query)
            if statement.collection == nil, trimmed(collection).isEmpty {
                return String(
                    localized: "widgetDraft.enterACollectionOr",
                    defaultValue: "Enter a collection, or name one in the query: db.orders.find().")
            }
        } catch {
            return error.message
        }
        if kind == .chart, trimmed(x).isEmpty {
            return mark == .pie
                ? String(localized: "widgetDraft.chooseTheFieldFor", defaultValue: "Choose the field for the slices.")
                : String(
                    localized: "widgetDraft.chooseTheFieldForThe", defaultValue: "Choose the field for the x axis.")
        }
        return nil
    }

    private var builtProblem: String? {
        if trimmed(collection).isEmpty {
            return String(localized: "widgetDraft.chooseACollection", defaultValue: "Choose a collection.")
        }
        let chart = builtChart
        if kind == .chart {
            switch mark {
            case .point:
                if chart.fields.count < 2 {
                    return String(
                        localized: "widgetDraft.chooseTheFieldsFor",
                        defaultValue: "Choose the fields for the x and y axes.")
                }
            case .pie:
                if chart.dimension == nil {
                    return String(
                        localized: "widgetDraft.chooseTheFieldFor", defaultValue: "Choose the field for the slices.")
                }
            case .heatmap:
                if chart.dimension == nil {
                    return String(
                        localized: "widgetDraft.chooseTheFieldForTheColumns",
                        defaultValue: "Choose the field for the columns.")
                }
                if chart.series == nil {
                    return String(
                        localized: "widgetDraft.chooseTheFieldForTheRows",
                        defaultValue: "Choose the field for the rows.")
                }
            case .bar, .line, .area:
                if chart.dimension == nil {
                    return String(
                        localized: "widgetDraft.chooseTheFieldForThe", defaultValue: "Choose the field for the x axis.")
                }
            }
        }
        do throws(ChartQueryError) {
            _ = try ChartPipeline.build(chart, limit: limit)
        } catch {
            return error.message
        }
        return nil
    }

    /// `chart` with only what this kind of widget uses (a number has no category; a pie no series; a scatter plot
    /// plots raw fields), so the file keeps nothing that doesn't show.
    public var builtChart: ChartQuery {
        var chart = chart
        chart.dimension = chart.dimension.flatMap { $0.field.isEmpty ? nil : $0 }
        chart.series = chart.series.flatMap { $0.field.isEmpty ? nil : $0 }
        chart.fields = chart.fields.filter { !$0.isEmpty }
        switch kind {
        case .metric:
            chart.dimension = nil
            chart.series = nil
            chart.fields = []
            if chart.measures.isEmpty { chart.measures = [ChartMeasure()] }
            chart.measures = Array(chart.measures.prefix(1))
        case .chart where mark == .point:
            chart.dimension = nil
            chart.series = nil
            chart.measures = []
            chart.fields = Array(chart.fields.prefix(2))
        case .chart:
            chart.fields = []
            if mark == .pie { chart.series = nil }
            if chart.measures.isEmpty { chart.measures = [ChartMeasure()] }
            if mark == .pie || mark == .heatmap { chart.measures = Array(chart.measures.prefix(1)) }
        case .table:
            if chart.isGrouped { chart.fields = [] }
        case .text:
            break
        }
        return chart
    }

    /// The widget, or nil while `problem` isn't nil.
    public var widget: DashboardWidget? {
        guard problem == nil else { return nil }
        let widgetKind: DashboardWidget.Kind =
            switch kind {
            case .chart where isBuilt:
                // The builder names the rows; the spec only keeps the mark.
                .chart(ChartSpec(mark: mark, x: ""))
            case .chart:
                .chart(
                    ChartSpec(mark: mark, x: trimmed(x), y: optional(y), series: mark == .pie ? nil : optional(series)))
            case .table where isBuilt:
                .table(TableSpec())
            case .table:
                .table(
                    TableSpec(columns: columns.split(separator: ",").map { trimmed(String($0)) }.filter { !$0.isEmpty })
                )
            case .metric where isBuilt:
                .metric(MetricSpec(unit: optional(unit)))
            case .metric:
                .metric(MetricSpec(field: optional(field), unit: optional(unit)))
            case .text:
                .text(text)
            }
        let source: DataSource? =
            if kind == .text {
                nil
            } else if isBuilt {
                // The build is what runs; no generated text, which would change with every relative date filter.
                DataSource(
                    connection: trimmed(connection), database: trimmed(database), collection: optional(collection),
                    query: "", limit: limit, chart: builtChart)
            } else {
                DataSource(
                    connection: trimmed(connection), database: trimmed(database), collection: optional(collection),
                    query: query, limit: limit)
            }
        return DashboardWidget(
            id: id, title: trimmed(title), kind: widgetKind, source: source, width: width, height: height)
    }

    /// Switches a built widget to a typed query (the builder's escape hatch): the query becomes the generated
    /// pipeline, which can then be edited freely. One way: typed queries don't turn back into builds. A query the
    /// user typed is never replaced: only an empty one, or the one generated last time, follows the build (with the
    /// settings that name its rows).
    public mutating func convertToQuery(now: Date = Date()) {
        guard isBuilt else { return }
        isBuilt = false
        guard trimmed(query).isEmpty || query == generatedQuery else { return }
        let name = trimmed(collection)
        if let pipeline = try? ChartPipeline.build(builtChart, now: now, limit: limit), !name.isEmpty {
            query = QueryStatement.aggregate(collection: name, pipeline: pipeline).rendered(collection: name)
            generatedQuery = query
        }
        if kind == .chart {
            let spec = ChartPipeline.chartSpec(for: builtChart, mark: mark)
            x = spec.x
            y = spec.y ?? ""
            series = spec.series ?? ""
        }
        if kind == .metric { field = ChartPipeline.names(for: builtChart).values.first ?? "" }
    }

    private func trimmed(_ value: String) -> String { value.trimmingCharacters(in: .whitespacesAndNewlines) }
    private func optional(_ value: String) -> String? { trimmed(value).isEmpty ? nil : trimmed(value) }
}
