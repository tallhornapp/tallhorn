import BisonDomain
import Foundation
import MCPCore
import MCPPolicy
import MCPWire

/// Refusals of dashboard changes that the policy and the app both give agents, in one wording.
public enum DashboardRefusal {
    /// A widget put on a connection names it by its name, and agents don't change what a name means on this Mac
    /// (DSH-02): the name must already mean that connection. Says neither which other connection it means nor why.
    public static func nameMeansAnotherConnection(_ name: String) -> String {
        "On this Mac, dashboards take the name “\(name)” to mean another connection (or more than one), and agents "
            + "don't change what a name means. Ask the user to choose the connection for this widget in Tallhorn, or to "
            + "rename one of the connections. To change a widget without moving it, leave out `connection`."
    }

    /// A widget whose connection name means no connection on this Mac runs nowhere; what it reads is the user's to set
    /// when they choose its connection (DSH-02).
    public static let runsNowhere =
        "This widget's connection name doesn't mean any connection on this Mac, so agents can't change what it reads. "
        + "Pass `connection` to put it on one, or ask the user to choose its connection in Tallhorn."
}

/// Dashboards for agents (DSH-07): read them, build and change them, show them to the user, and delete them (with
/// the user's approval). Agents never get a widget's data here; they read data with find/aggregate under their own
/// level. Every call goes through `BisonPolicyEngine`, which checks the connections a dashboard or widget uses.
enum DashboardTools {
    static var all: [(ToolDefinition, BisonTool.Body)] {
        [
            (listDefinition, list),
            (openDefinition, open),
            (saveDefinition, save),
            (saveWidgetDefinition, saveWidget),
            (removeWidgetDefinition, removeWidget),
            (deleteDefinition, delete),
        ]
    }

    // MARK: - list_dashboards

    static let listDefinition = ToolDefinition(
        name: "list_dashboards", title: "List dashboards",
        description:
            "Lists the user's dashboards (id, title, refresh, widgets). Pass `id` for one dashboard with every "
            + "widget's settings (connection, database, collection, query, chart fields, columns, size, position), "
            + "which is what save_dashboard_widget changes. Sources are shown only for connections you can see.",
        inputSchema: .object(["id": JSONSchema.string(description: "A dashboard id, for its full settings.")]),
        outputSchema: Schemas.output(["dashboards": .array(of: dashboardOutput)]),
        annotations: ToolAnnotations(
            readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false))

    /// One dashboard as listed: `widget_count` in the list, every widget's settings with `id`.
    static let dashboardOutput = Schemas.record([
        "id": .string(), "title": .string(), "refresh": .string(), "widget_count": .integer(),
        "widgets": .array(
            of: Schemas.record([
                "id": .string(), "title": .string(), "type": .string(enum: ["chart", "table", "metric", "text"]),
                "position": .integer(), "width": .integer(), "height": .string(), "text": .string(),
                "connection": JSONSchema(
                    types: [.string, .null], description: "Null when this widget's source isn't available to you."),
                "database": .string(), "collection": Schemas.optionalString, "query": .string(), "limit": .integer(),
                "build": Schemas.record(), "chart": .string(), "x": .string(), "y": Schemas.optionalString,
                "series": Schemas.optionalString, "columns": .array(of: .string()), "field": Schemas.optionalString,
                "unit": Schemas.optionalString,
            ])),
    ])

    static let list: BisonTool.Body = { (invocation) throws(ToolFailure) in
        // Dashboards describe the user's connections; with none visible to agents, there's nothing to list.
        guard await seesAnyConnection(invocation) else {
            if let id = invocation.arguments.raw["id"]?.stringValue { throw notFound(id) }
            invocation.annotate(count: 0)
            return .structured(["dashboards": []])
        }
        let dashboards = await invocation.environment.app.dashboards()
        if let id = invocation.arguments.raw["id"]?.stringValue {
            guard let dashboard = dashboards.first(where: { $0.id == id }) else { throw notFound(id) }
            invocation.annotate(count: 1)
            return ResultShaper.wrappedStructured(
                ["dashboards": .array([await object(dashboard, detailed: true, invocation)])])
        }
        var listed: [JSONValue] = []
        for dashboard in dashboards { listed.append(await object(dashboard, detailed: false, invocation)) }
        invocation.annotate(count: listed.count)
        // Dashboards are shared files (DSH-05): titles and text widgets are untrusted, like documents (MCP-33).
        return ResultShaper.wrappedStructured(["dashboards": .array(listed)])
    }

    static func object(_ dashboard: AppDashboard, detailed: Bool, _ invocation: ToolInvocation) async -> JSONValue {
        var widgets: [JSONValue] = []
        for (position, entry) in dashboard.widgets.enumerated() {
            var object: [String: JSONValue] = [
                "id": .string(entry.widget.id), "title": .string(entry.widget.title),
                "type": .string(typeName(entry.widget.kind)),
            ]
            if detailed {
                object["position"] = .int(Int64(position))
                object["width"] = .int(Int64(entry.widget.width))
                object["height"] = .string(entry.widget.height.rawValue)
                if case .text(let markdown) = entry.widget.kind { object["text"] = .string(markdown) }
                // A widget's source and settings are shown only for a connection the agent can see, scrubbed like
                // its data: field names and queries describe that connection's data.
                if let id = entry.connectionID, let connection = await invocation.directory.connection(id),
                    connection.isVisible, let source = entry.widget.source,
                    connection.allows(database: source.database)
                {
                    let redactor = invocation.settings.redactor(for: connection)
                    object["connection"] = .string(connection.id)
                    object["database"] = .string(source.database)
                    object["collection"] = source.collection.map(JSONValue.string) ?? .null
                    object["query"] = .string(redactor.scrub(source.query))
                    object["limit"] = .int(Int64(source.limit))
                    if let chart = source.chart { object["build"] = buildJSON(chart, redactor: redactor) }
                    for (key, value) in settings(entry.widget.kind) { object[key] = value }
                } else if entry.widget.source != nil {
                    object["connection"] = .null
                }
            }
            widgets.append(.object(object))
        }
        var result: [String: JSONValue] = [
            "id": .string(dashboard.id), "title": .string(dashboard.title),
            "refresh": .string(refreshName(dashboard.refresh)), "widgets": .array(widgets),
        ]
        if !detailed { result["widget_count"] = .int(Int64(dashboard.widgets.count)) }
        return .object(result)
    }

    static func typeName(_ kind: DashboardWidget.Kind) -> String {
        switch kind {
        case .chart: "chart"
        case .table: "table"
        case .metric: "metric"
        case .text: "text"
        }
    }

    private static func settings(_ kind: DashboardWidget.Kind) -> [String: JSONValue] {
        switch kind {
        case .chart(let spec):
            [
                "chart": .string(spec.mark.rawValue), "x": .string(spec.x),
                "y": spec.y.map(JSONValue.string) ?? .null, "series": spec.series.map(JSONValue.string) ?? .null,
            ]
        case .table(let spec):
            ["columns": .array(spec.columns.map(JSONValue.string))]
        case .metric(let spec):
            ["field": spec.field.map(JSONValue.string) ?? .null, "unit": spec.unit.map(JSONValue.string) ?? .null]
        case .text:
            [:]
        }
    }

    // MARK: - open_dashboard

    static let openDefinition = ToolDefinition(
        name: "open_dashboard", title: "Open a dashboard",
        description:
            "Shows a dashboard in Tallhorn for the user; its widgets run there (widgets on production connections wait "
            + "for the user). You get no data back. Needs show_in_app on every connection the dashboard uses.",
        inputSchema: .object(
            [
                "id": JSONSchema.string(description: "From list_dashboards.", minLength: 1),
                "activate": Schemas.activate,
            ],
            required: ["id"]),
        outputSchema: Schemas.output(["id": .string(), "activated": .boolean(), "data_returned": .boolean()]),
        annotations: ToolAnnotations(
            readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: false))

    static let open: BisonTool.Body = { (invocation) throws(ToolFailure) in
        let id = try invocation.arguments.string("id")
        let checked = try await requireChecked(id, invocation)
        let activate = AppControlTools.activation(invocation)
        let app = invocation.environment.app
        let activated = try await perform { () async throws(AppControlError) in
            try await app.openDashboard(checked, activate: activate)
        }
        invocation.annotate(count: 1)
        return .structured(["id": .string(id), "activated": .bool(activated), "data_returned": false])
    }

    // MARK: - save_dashboard

    static let refreshNames = ["off", "1m", "5m", "15m"]

    static let saveDefinition = ToolDefinition(
        name: "save_dashboard", title: "Create or change a dashboard",
        description:
            "Creates a dashboard (omit `id`; `title` required) or changes dashboard `id`'s title and refresh "
            + "interval, then shows it to the user. Add widgets with save_dashboard_widget. Dashboards are files the "
            + "user may share with their team.",
        inputSchema: .object([
            "id": JSONSchema.string(description: "The dashboard to change; omit to create one."),
            "title": JSONSchema.string(description: "Title.", minLength: 1, maxLength: Dashboard.maxTitleLength),
            "refresh": JSONSchema.string(
                description: "How often it re-runs while open: off, 1m, 5m or 15m.", enum: refreshNames),
            "activate": Schemas.activate,
        ]),
        outputSchema: Schemas.output(["dashboard": .string(), "created": .boolean(), "activated": .boolean()]),
        annotations: ToolAnnotations(
            readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: false))

    static let save: BisonTool.Body = { (invocation) throws(ToolFailure) in
        let arguments = invocation.arguments
        let id = arguments.raw["id"]?.stringValue
        let title = try trimmedTitle(arguments.raw["title"]?.stringValue)
        guard id != nil || title != nil else {
            throw invalid("Pass `title` to create a dashboard, or `id` to change one.")
        }
        let checked: AppDashboard?
        if let id {
            checked = try await requireChecked(id, invocation)
        } else {
            try await requireVisibleConnectionToCreate(invocation)
            checked = nil
        }
        let refresh = arguments.raw["refresh"]?.stringValue.map(refresh(named:))
        let activate = AppControlTools.activation(invocation)
        let app = invocation.environment.app
        let outcome = try await perform { () async throws(AppControlError) in
            try await app.saveDashboard(checked, title: title, refresh: refresh, activate: activate)
        }
        invocation.annotate(count: 1)
        return .structured([
            "dashboard": .string(outcome.dashboardID), "created": .bool(outcome.created),
            "activated": .bool(outcome.activated),
        ])
    }

    // MARK: - save_dashboard_widget

    /// "number" is what Bison calls a metric (QA F-M13-6: the builder and DSH-03 say Number): accepted as the same.
    static let widgetTypes = ["chart", "table", "metric", "number", "text"]

    static let saveWidgetDefinition = ToolDefinition(
        name: "save_dashboard_widget", title: "Add or change a dashboard widget",
        description:
            "Adds a widget to a dashboard, or changes one (pass `widget`; only the fields you pass change), and shows "
            + "the dashboard to the user. Widgets are charts, tables or metrics that run one read-only Query Builder "
            + "query on `connection` (show_in_app level), or markdown text. Pass `dashboard` (an id) or, to add to a "
            + "new dashboard, `new_dashboard` (a title). Charts plot `x` against `y` (omit `y` to count rows per x); "
            + "group with $group in the query for totals. `position` moves the widget (0 is first). The file names "
            + "the connection by its name, never its address.",
        inputSchema: .object([
            "dashboard": JSONSchema.string(description: "A dashboard id from list_dashboards."),
            "new_dashboard": JSONSchema.string(
                description: "Title for a new dashboard (instead of `dashboard`; adding only).",
                maxLength: Dashboard.maxTitleLength),
            "widget": JSONSchema.string(description: "The widget to change; omit to add one."),
            "type": JSONSchema.string(
                description: "chart, table, metric (a Number widget in Tallhorn; \"number\" works too) or text.",
                enum: widgetTypes),
            "title": JSONSchema.string(description: "Widget title.", maxLength: Dashboard.maxTitleLength),
            "connection": JSONSchema.string(description: "Connection id from list_connections (data widgets)."),
            "database": JSONSchema.string(description: "Database name (data widgets)."),
            "collection": JSONSchema.string(description: "Collection when the query doesn't name one; \"\" clears it."),
            "query": QueryTools.queryText,
            "build": .object(
                [:], additionalProperties: true,
                description:
                    "Build the widget visually instead of `query` (as in Tallhorn's widget builder): { dimension: { field, "
                    + "binning?: period|cyclic|number, unit?: year|quarter|month|week|day|hour|monthOfYear|dayOfWeek|"
                    + "hourOfDay, size?, array?: unwind|length|element, index? }, series?: {…same}, measures?: [{ field?, "
                    + "aggregate: count|countDistinct|sum|mean|min|max, label? }], fields?: [paths] (tables, scatter), "
                    + "filters?: [{ field, type: oneOf|noneOf|between|last|exists|contains, values?, min?, max?, "
                    + "amount?, unit?, exists?, text? }], sort?: categoryAscending|categoryDescending|valueAscending|"
                    + "valueDescending, limit?, others? }. Filter values are shell literals: 'paid', 42, true, "
                    + "ISODate(\"2026-01-01\"). Needs `collection`."),
            "chart": JSONSchema.string(
                description: "Chart kind (default bar).", enum: ChartSpec.Mark.allCases.map(\.rawValue)),
            "x": JSONSchema.string(description: "Chart: field path for the x axis or pie slices."),
            "y": JSONSchema.string(description: "Chart: field path for values; \"\" counts rows."),
            "series": JSONSchema.string(
                description: "Chart: field path that splits values into series; \"\" for none."),
            "columns": .array(of: .string(), description: "Table: field paths to show ([] for all).", maxItems: 50),
            "field": JSONSchema.string(
                description: "Metric: field of the first row (\"\" for the count or first number)."),
            "unit": JSONSchema.string(description: "Metric: unit shown after the value."),
            "text": JSONSchema.string(description: "Text: markdown (bold, italic, code; links are removed)."),
            "limit": .integer(description: "Rows read (1–1000, default 200).", minimum: 1, maximum: 1_000),
            "width": .integer(description: "Columns of 4 (default 2).", minimum: 1, maximum: 4),
            "height": JSONSchema.string(description: "small, medium or large.", enum: ["small", "medium", "large"]),
            "position": .integer(description: "Where it goes, 0 = first.", minimum: 0, maximum: 49),
            "activate": Schemas.activate,
        ]),
        outputSchema: Schemas.output([
            "dashboard": .string(), "widget": .string(), "created": .boolean(), "activated": .boolean(),
        ]),
        annotations: ToolAnnotations(
            readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: false))

    static let saveWidget: BisonTool.Body = { (invocation) throws(ToolFailure) in
        let arguments = invocation.arguments
        let dashboardID = arguments.raw["dashboard"]?.stringValue
        let newTitle = try trimmedTitle(arguments.raw["new_dashboard"]?.stringValue)
        guard (dashboardID == nil) != (newTitle == nil) else {
            throw invalid("Pass either `dashboard` (an id from list_dashboards) or `new_dashboard` (a title).")
        }
        let checked: AppDashboard?
        if let dashboardID {
            checked = try await requireChecked(dashboardID, invocation)
        } else {
            try await requireVisibleConnectionToCreate(invocation)
            checked = nil
        }
        // The widget as the policy checked it: the app changes the dashboard only while it's still that version.
        let existing = try existingWidget(in: checked, invocation)
        let connection: AgentConnection? = arguments.raw["connection"] == nil ? nil : try await invocation.connection()
        let widget = try merged(existing?.widget, arguments, connectionName: connection?.name)
        // Checked here too, against the merged widget and the connection it will run on (MCP-02). Every database the
        // widget's query or build uses counts, `$lookup` targets included.
        if let source = widget.source {
            var target = connection
            if target == nil, let current = existing?.connectionID {
                target = await invocation.directory.connection(current)
            }
            if let target, let operation = DatabaseAllowlist.operation(of: source),
                DatabaseAllowlist.violation(operation, on: target) != nil
            {
                throw ToolFailure(
                    .denied,
                    "This widget would use a database that agents may not use on “\(target.name)”. Ask the user to "
                        + "allow it in the connection's Agents settings.")
            }
        }
        if let source = widget.source {
            let collection = (try? QueryStatementParser.parse(source.query))?.collection ?? source.collection
            invocation.annotate(
                connection: connection?.id ?? existing?.connectionID,
                namespace: collection.map { MongoNamespace(database: source.database, collection: $0) })
        }
        let position = arguments.raw["position"].map { _ in arguments.int("position", default: 0) }
        let activate = AppControlTools.activation(invocation)
        let app = invocation.environment.app
        let outcome = try await perform { () async throws(AppControlError) in
            try await app.saveDashboardWidget(
                widget, connectionID: connection?.id, to: checked, newTitle: newTitle, position: position,
                activate: activate)
        }
        invocation.annotate(count: 1)
        return .structured([
            "dashboard": .string(outcome.dashboardID), "widget": .string(outcome.widgetID),
            "created": .bool(outcome.created), "activated": .bool(outcome.activated),
        ])
    }

    /// The widget `widget` in `dashboard` (as the policy checked it) when changing one; nil when adding.
    static func existingWidget(in dashboard: AppDashboard?, _ invocation: ToolInvocation) throws(ToolFailure)
        -> AppDashboard.Widget?
    {
        guard let widgetID = invocation.arguments.raw["widget"]?.stringValue else { return nil }
        guard let dashboard else { throw invalid("To change a widget, pass its `dashboard` too.") }
        guard let widget = dashboard.widgets.first(where: { $0.widget.id == widgetID }) else {
            throw ToolFailure(.notFound, "No widget “\(widgetID)” in “\(dashboard.title)”. Call list_dashboards.")
        }
        return widget
    }

    /// A text argument of `save_dashboard_widget` as the widget keeps it: trimmed of spaces and newlines, "" clears the
    /// field (nil), and leaving it out keeps `current`. The policy reads the database and collection through this too,
    /// so it checks the names the widget will use (`"local\n"` is `local`).
    static func trimmedArgument(_ key: String, in arguments: ToolArguments, current: String?) -> String? {
        guard let value = arguments.raw[key]?.stringValue else { return current }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// `existing` with the fields the agent passed (all of them, for a new widget), validated like the editor.
    static func merged(_ existing: DashboardWidget?, _ arguments: ToolArguments, connectionName: String?)
        throws(ToolFailure) -> DashboardWidget
    {
        func string(_ key: String) -> String? { arguments.raw[key]?.stringValue }
        func optional(_ key: String, _ current: String?) -> String? {
            trimmedArgument(key, in: arguments, current: current)
        }
        guard let type = (string("type").map { $0 == "number" ? "metric" : $0 }) ?? existing.map({ typeName($0.kind) })
        else {
            throw invalid("Pass `type`: chart, table, metric or text.")
        }
        guard let title = try trimmedTitle(string("title")) ?? existing?.title else { throw invalid("Pass `title`.") }
        let built = arguments.raw["build"] != nil || (string("query") == nil && existing?.source?.chart != nil)
        let kind = try widgetKind(type, existing: existing?.kind, arguments, optional: optional, built: built)

        var source: DataSource?
        if type != "text" {
            let old = existing?.source
            guard let alias = connectionName ?? old?.connection else {
                throw invalid("Pass `connection`: the widget's data comes from a connection.")
            }
            guard let database = optional("database", old?.database) else { throw invalid("Pass `database`.") }
            let collection = optional("collection", old?.collection)
            let limit = arguments.int("limit", default: old?.limit ?? DataSource.defaultLimit)
            // A new build, a new query, or whichever the widget had.
            if let chart = try build(arguments) ?? (string("query") == nil ? old?.chart : nil) {
                guard let collection else { throw invalid("A built widget needs `collection`.") }
                try validate(chart, type: type, mark: string("chart").flatMap(ChartSpec.Mark.init(rawValue:)))
                source = DataSource(
                    connection: alias, database: database, collection: collection, query: "", limit: limit,
                    chart: chart)
            } else {
                guard let query = string("query") ?? old?.query, !query.isEmpty else {
                    throw invalid("Pass `query`, or `build` to build the widget from fields.")
                }
                let statement = try QueryTools.parse(query)
                guard !statement.writesData else {
                    throw invalid("Dashboards only read: $out and $merge aren't allowed.")
                }
                guard statement.collection != nil || collection != nil else {
                    throw invalid("Name the collection: pass `collection` or write db.<collection>.find(…).")
                }
                source = DataSource(
                    connection: alias, database: database, collection: collection, query: query, limit: limit)
            }
        }
        return DashboardWidget(
            id: existing?.id ?? DashboardWidget.newID(), title: title, kind: kind, source: source,
            width: arguments.int("width", default: existing?.width ?? 2),
            height: string("height").flatMap(DashboardWidget.Height.init(rawValue:)) ?? existing?.height ?? .medium)
    }

    private static func widgetKind(
        _ type: String, existing: DashboardWidget.Kind?, _ arguments: ToolArguments,
        optional: (String, String?) -> String?, built: Bool
    ) throws(ToolFailure) -> DashboardWidget.Kind {
        switch (type, existing) {
        case ("chart", let current) where built:
            // A build names its own rows; the spec keeps only the mark.
            let spec: ChartSpec? = if case .chart(let spec)? = current { spec } else { nil }
            let mark = arguments.raw["chart"]?.stringValue.flatMap(ChartSpec.Mark.init(rawValue:)) ?? spec?.mark ?? .bar
            return .chart(ChartSpec(mark: mark, x: ""))
        case ("table", _) where built:
            return .table(TableSpec())
        case ("metric", let current) where built:
            let spec: MetricSpec? = if case .metric(let spec)? = current { spec } else { nil }
            return .metric(MetricSpec(unit: optional("unit", spec?.unit)))
        case ("chart", let current):
            let spec: ChartSpec? = if case .chart(let spec)? = current { spec } else { nil }
            guard let x = optional("x", spec?.x) else {
                throw invalid("A chart needs `x`: the field for the x axis or pie slices.")
            }
            let mark = arguments.raw["chart"]?.stringValue.flatMap(ChartSpec.Mark.init(rawValue:)) ?? spec?.mark ?? .bar
            return .chart(
                ChartSpec(
                    mark: mark, x: x, y: optional("y", spec?.y),
                    series: mark == .pie ? nil : optional("series", spec?.series)))
        case ("table", let current):
            let columns: [String] = if case .table(let spec)? = current { spec.columns } else { [] }
            return .table(
                TableSpec(columns: arguments.raw["columns"]?.arrayValue?.compactMap(\.stringValue) ?? columns))
        case ("metric", let current):
            let spec: MetricSpec? = if case .metric(let spec)? = current { spec } else { nil }
            return .metric(MetricSpec(field: optional("field", spec?.field), unit: optional("unit", spec?.unit)))
        case ("text", let current):
            let markdown: String = if case .text(let text)? = current { text } else { "" }
            return .text(arguments.raw["text"]?.stringValue ?? markdown)
        default:
            throw invalid("`type` must be chart, table, metric (a Number widget) or text.")
        }
    }

    /// The `build` argument as a chart query, or nil when there's none.
    static func build(_ arguments: ToolArguments) throws(ToolFailure) -> ChartQuery? {
        guard let value = arguments.raw["build"] else { return nil }
        guard case .object = value, let data = try? JSONEncoder().encode(value) else {
            throw invalid("`build` must be an object.")
        }
        do throws(DashboardFileError) {
            return try DashboardFile.decodeBuild(data)
        } catch {
            throw invalid("`build` isn't valid: \(error.message)")
        }
    }

    /// What the builder checks: the pipeline compiles, and the chart has the fields its type plots.
    static func validate(_ chart: ChartQuery, type: String, mark: ChartSpec.Mark?) throws(ToolFailure) {
        do throws(ChartQueryError) {
            _ = try ChartPipeline.build(chart, limit: DataSource.maxLimit)
        } catch {
            throw invalid("`build` isn't complete: \(error.message)")
        }
        guard type == "chart" else { return }
        switch mark ?? .bar {
        case .point:
            guard chart.fields.count >= 2 else {
                throw invalid("A scatter plot's `build` needs two `fields`: x and y.")
            }
        case .heatmap:
            guard chart.dimension != nil, chart.series != nil else {
                throw invalid("A heatmap's `build` needs `dimension` (columns) and `series` (rows).")
            }
        default:
            guard chart.dimension != nil else { throw invalid("A chart's `build` needs `dimension`: the x axis.") }
        }
    }

    /// A build for an agent to read: filter values on redacted fields are hidden, like their data.
    static func buildJSON(_ chart: ChartQuery, redactor: Redactor) -> JSONValue {
        var chart = chart
        let hidden = "[redacted]"
        chart.filters = chart.filters.map { filter in
            guard redactor.redacts(path: filter.field) else {
                return filter
            }
            var copy = filter
            switch filter.condition {
            case .oneOf(let values): copy.condition = .oneOf(values.map { _ in hidden })
            case .noneOf(let values): copy.condition = .noneOf(values.map { _ in hidden })
            case .between(let min, let max):
                copy.condition = .between(min: min.map { _ in hidden }, max: max.map { _ in hidden })
            case .contains: copy.condition = .contains(hidden)
            case .last, .exists: break
            }
            return copy
        }
        return (try? JSONDecoder().decode(JSONValue.self, from: DashboardFile.encodeBuild(chart))) ?? [:]
    }

    /// Arguments for the audit log (`AuditRedaction`): a build's filter values on redacted fields are hidden, as
    /// `buildJSON` hides them from agents. Works on the arguments as sent, valid or not.
    static func hidingFilterValues(_ arguments: JSONValue, redactor: Redactor) -> JSONValue {
        guard case .object(var object) = arguments, case .object(var build)? = object["build"],
            case .array(let filters)? = build["filters"]
        else { return arguments }
        let hidden = JSONValue.string(Redactor.placeholder)
        build["filters"] = .array(
            filters.map { filter in
                guard case .object(var members) = filter, let field = members["field"]?.stringValue,
                    redactor.redacts(path: field)
                else { return filter }
                for key in ["values", "min", "max", "text"] {
                    switch members[key] {
                    case .array(let values)?: members[key] = .array(values.map { _ in hidden })
                    case nil, .null?: break
                    default: members[key] = hidden
                    }
                }
                return .object(members)
            })
        object["build"] = .object(build)
        return .object(object)
    }

    // MARK: - remove_dashboard_widget

    static let removeWidgetDefinition = ToolDefinition(
        name: "remove_dashboard_widget", title: "Remove a dashboard widget",
        description:
            "Removes a widget from a dashboard and shows the dashboard to the user, who can undo it in Tallhorn (⌘Z).",
        inputSchema: .object(
            [
                "dashboard": JSONSchema.string(description: "A dashboard id.", minLength: 1),
                "widget": JSONSchema.string(description: "The widget id.", minLength: 1),
                "activate": Schemas.activate,
            ], required: ["dashboard", "widget"]),
        outputSchema: Schemas.output(["dashboard": .string(), "widget": .string(), "activated": .boolean()]),
        annotations: ToolAnnotations(
            readOnlyHint: false, destructiveHint: true, idempotentHint: true, openWorldHint: false))

    static let removeWidget: BisonTool.Body = { (invocation) throws(ToolFailure) in
        let dashboard = try invocation.arguments.string("dashboard")
        let widget = try invocation.arguments.string("widget")
        let checked = try await requireChecked(dashboard, invocation)
        let activate = AppControlTools.activation(invocation)
        let app = invocation.environment.app
        let activated = try await perform { () async throws(AppControlError) in
            try await app.removeDashboardWidget(widget, from: checked, activate: activate)
        }
        invocation.annotate(count: 1)
        return .structured(["dashboard": .string(dashboard), "widget": .string(widget), "activated": .bool(activated)])
    }

    // MARK: - delete_dashboard

    static let deleteDefinition = ToolDefinition(
        name: "delete_dashboard", title: "Delete a dashboard",
        description:
            "Moves a dashboard's file to the Trash after the user approves it in Tallhorn. Needs show_in_app on every "
            + "connection it uses.",
        inputSchema: .object(
            ["id": JSONSchema.string(description: "The dashboard id.", minLength: 1)], required: ["id"]),
        outputSchema: Schemas.output(["dashboard": .string(), "deleted": .boolean()]),
        annotations: ToolAnnotations(
            readOnlyHint: false, destructiveHint: true, idempotentHint: true, openWorldHint: false))

    static let delete: BisonTool.Body = { (invocation) throws(ToolFailure) in
        let id = try invocation.arguments.string("id")
        try await requireChecked(id, invocation)
        // Only the user's approval deletes; the policy asks for every dashboard it finds.
        guard invocation.context.annotations[PolicyVerdictKey.self] == .confirmed else { throw notFound(id) }
        let app = invocation.environment.app
        try await perform { () async throws(AppControlError) in try await app.deleteDashboard(id) }
        invocation.annotate(count: 1)
        return .structured(["dashboard": .string(id), "deleted": true])
    }

    // MARK: - Helpers

    static func notFound(_ id: String) -> ToolFailure {
        ToolFailure(.notFound, "No dashboard “\(id)”. Call list_dashboards.")
    }

    static func seesAnyConnection(_ invocation: ToolInvocation) async -> Bool {
        await invocation.directory.connections().contains(where: \.isVisible)
    }

    /// The dashboard a call may act on: the one the policy found and checked (`CheckedDashboardKey`), as it checked it,
    /// and only while agents can see a connection. Dashboards describe the user's connections: while agents see none,
    /// no dashboard exists for them (as `list_dashboards` lists none), whichever id they try.
    @discardableResult
    static func requireChecked(_ id: String, _ invocation: ToolInvocation) async throws(ToolFailure) -> AppDashboard {
        guard let checked = invocation.context.annotations[CheckedDashboardKey.self], checked.id == id,
            await seesAnyConnection(invocation)
        else { throw notFound(id) }
        return checked
    }

    /// Creating one needs a visible connection too: a new dashboard's name is made unique, so the id it gets would
    /// tell which dashboards exist.
    static func requireVisibleConnectionToCreate(_ invocation: ToolInvocation) async throws(ToolFailure) {
        guard await seesAnyConnection(invocation) else {
            throw ToolFailure(
                .denied,
                "Agents can't use any connection in Tallhorn, so dashboards aren't available to them. The user chooses "
                    + "what agents may use in each connection's Agents settings.")
        }
    }

    static func refreshName(_ refresh: Dashboard.Refresh) -> String {
        switch refresh {
        case .off: "off"
        case .oneMinute: "1m"
        case .fiveMinutes: "5m"
        case .fifteenMinutes: "15m"
        }
    }

    static func refresh(named name: String) -> Dashboard.Refresh {
        Dashboard.Refresh.allCases.first { refreshName($0) == name } ?? .off
    }

    /// nil when absent; an error when present but blank.
    static func trimmedTitle(_ value: String?) throws(ToolFailure) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw invalid("A title can't be empty.") }
        return String(trimmed.prefix(Dashboard.maxTitleLength))
    }

    /// App errors as tool errors (the app's messages name no data).
    static func perform<T: Sendable>(_ body: () async throws(AppControlError) -> T) async throws(ToolFailure) -> T {
        do {
            return try await body()
        } catch {
            switch error {
            case .unavailable(let message): throw ToolFailure(.appUnavailable, message)
            case .notFound(let message): throw ToolFailure(.notFound, message)
            case .rejectedByUser(let message): throw ToolFailure(.userRejected, message)
            case .failed(let message): throw ToolFailure(.queryFailed, message)
            }
        }
    }
}
