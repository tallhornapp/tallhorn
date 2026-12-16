import AppKit
import BSONCore
import BisonAXID
import BisonDomain
import BisonDriver
import BisonFeatures
import BisonTestSupport
import Foundation
import MCPAudit
import SnapshotTesting
import SuiteCore
import SuiteDesign
import SuiteKeychain
import SuiteStorage
import SuiteTestSupport
import SuiteUI
import SwiftUI
import Testing

@testable import BisonUI

@MainActor
private func snapshot(
    _ view: some View, _ name: String, _ appearance: SnapshotAppearance = .light,
    size: CGSize = CGSize(width: 1000, height: 700), testName: String = #function
) {
    assertHostedSnapshot(
        of: view, size: size, appearance: appearance, as: .image(precision: 0.995, perceptualPrecision: 0.98),
        named: "\(name)-\(appearance.rawValue)", testName: testName)
}

private let sample = ConnectionProfile(name: "Sample", uri: "mongodb://sample")
private let production = ConnectionProfile(name: "Prod", uri: "mongodb://prod", environment: .production)

/// The demo dashboard on the sample data, run, with a fixed "updated" time.
@MainActor
private func demo(connections: [ConnectionProfile] = [sample]) async throws -> (
    DashboardsModel, DashboardModel, WorkspaceModel
) {
    let workspace = WorkspaceModel(connections: connections, connector: ScriptedDatabaseConnector())
    let library = DashboardLibrary(store: InMemoryDashboards(DashboardLibrary.demoDashboards))
    let dashboards = DashboardsModel(
        workspace: workspace, library: library, clock: TestClock(), now: { Date(timeIntervalSince1970: 1_800_000_000) })
    await dashboards.reload()
    workspace.selection = .dashboard("Shop Overview")
    await dashboards.openSelection()
    let model = try #require(dashboards.current)
    await model.runAndWait()
    return (dashboards, model, workspace)
}

@MainActor
@Test(
    "a dashboard shows numbers, charts, a table and notes", .tags(.snapshot), .spec("DSH-03"),
    arguments: SnapshotAppearance.allCases)
func dashboardLoaded(appearance: SnapshotAppearance) async throws {
    let (_, model, workspace) = try await demo()
    for widget in model.dashboard.widgets where widget.runsQuery {
        guard case .loaded = model.state(of: widget) else {
            Issue.record("\(widget.title): \(model.state(of: widget))")
            continue
        }
    }
    snapshot(
        DashboardView(model: model, workspace: workspace), "loaded", appearance,
        size: CGSize(width: 1000, height: 1_000))
}

@MainActor
@Test("edit mode shows the title field, Add Widget and each widget's controls", .tags(.snapshot), .spec("DSH-06"))
func dashboardEditing() async throws {
    let (_, model, workspace) = try await demo()
    model.isEditing = true
    snapshot(DashboardView(model: model, workspace: workspace), "editing", size: CGSize(width: 1000, height: 1_000))
}

@MainActor
@Test(
    "widgets explain what they need (a connection or a fix), and production ones load like the rest",
    .tags(.snapshot),
    .spec("DSH-02", "DSH-05"))
func dashboardWidgetStates() async throws {
    let workspace = WorkspaceModel(connections: [sample, production], connector: ScriptedDatabaseConnector())
    let store = InMemoryDashboards()
    let dashboard = Dashboard(
        title: "States",
        widgets: [
            DashboardWidget(
                id: "a", title: "Unknown connection", kind: .metric(MetricSpec()),
                source: DataSource(
                    connection: "orders-prod", database: "qa_shop", query: "db.orders.countDocuments({})"),
                width: 1),
            DashboardWidget(
                id: "b", title: "Production", kind: .metric(MetricSpec()),
                source: DataSource(connection: "Prod", database: "qa_shop", query: "db.orders.countDocuments({})"),
                width: 1),
            DashboardWidget(
                id: "c", title: "Refused", kind: .table(TableSpec()),
                source: DataSource(connection: "Sample", database: "qa_shop", query: "db.orders.find({ $where: 'x' })"),
                width: 1),
            DashboardWidget(
                id: "d", title: "Empty", kind: .chart(ChartSpec(mark: .bar, x: "missing")),
                source: DataSource(connection: "Sample", database: "qa_shop", query: "db.orders.find().limit(5)"),
                width: 1),
            DashboardWidget(
                id: "e", title: "Nothing", kind: .metric(MetricSpec()),
                source: DataSource(connection: "Sample", database: "qa_shop", query: "db.orders.find({ nope: 1 })"),
                width: 1),
            DashboardWidget(
                id: "f", title: "No rows", kind: .table(TableSpec()),
                source: DataSource(connection: "Sample", database: "qa_shop", query: "db.orders.find({ nope: 1 })"),
                width: 1),
        ])
    try await store.save(dashboard, id: "states")
    let model = DashboardModel(
        id: "states", dashboard: dashboard, workspace: workspace, library: DashboardLibrary(store: store),
        clock: TestClock())
    await model.runAndWait()
    snapshot(DashboardView(model: model, workspace: workspace), "states", size: CGSize(width: 1000, height: 600))
}

@MainActor
@Test(
    "an empty dashboard invites adding a widget", .tags(.snapshot), .spec("DSH-06"),
    arguments: SnapshotAppearance.allCases)
func dashboardEmpty(appearance: SnapshotAppearance) async throws {
    let workspace = WorkspaceModel(connections: [sample], connector: ScriptedDatabaseConnector())
    let model = DashboardModel(
        id: "x", dashboard: Dashboard(title: "New Dashboard"), workspace: workspace,
        library: DashboardLibrary(store: InMemoryDashboards()), clock: TestClock())
    snapshot(
        DashboardView(model: model, workspace: workspace), "empty", appearance, size: CGSize(width: 900, height: 500))
}

@MainActor
@Test(
    "the sidebar lists dashboards under the Query Builder", .tags(.snapshot), .spec("DSH-01"),
    arguments: SnapshotAppearance.allCases)
func sidebarDashboards(appearance: SnapshotAppearance) async throws {
    let (dashboards, _, workspace) = try await demo()
    snapshot(
        SidebarView(model: workspace, showsQueryBuilder: true, dashboards: dashboards), "list", appearance,
        size: CGSize(width: 280, height: 260))
    let empty = DashboardsModel(workspace: workspace, library: DashboardLibrary(store: InMemoryDashboards()))
    snapshot(
        SidebarView(model: workspace, showsQueryBuilder: true, dashboards: empty), "empty", appearance,
        size: CGSize(width: 280, height: 200))
}

@MainActor
@Test("the main window shows the selected dashboard, titled, or why it can't open", .tags(.snapshot), .spec("DSH-01"))
func mainWindowDashboard() async throws {
    let (dashboards, _, workspace) = try await demo()
    snapshot(MainWindow(model: workspace, dashboards: dashboards), "open", size: CGSize(width: 1100, height: 700))
    workspace.selection = .dashboard("missing")
    await dashboards.openSelection()
    #expect(dashboards.openProblem != nil)
    snapshot(MainWindow(model: workspace, dashboards: dashboards), "problem", size: CGSize(width: 1000, height: 500))
}

@MainActor
@Test("only a selected dashboard shows the dashboard pane", .spec("FREE-01", "DSH-01"))
func dashboardPaneFollowsTheSelection() {
    #expect(DetailView.showsDashboard(.dashboard("Ops")))
    #expect(!DetailView.showsDashboard(.queryBuilder) && !DetailView.showsDashboard(nil))
}

@MainActor
@Test("dashboard notes render markdown without links", .spec("DSH-05"))
func dashboardMarkdownDropsLinks() {
    let text = DashboardMarkdown.render("**Paid** [click](https://example.com) `code`")
    #expect(String(text.characters) == "Paid click code")
    #expect(!text.runs.contains { $0.link != nil })
}

@MainActor
@Test("refresh intervals, heights and chart types have titles", .spec("DSH-03"))
func dashboardTitles() {
    #expect(Set(Dashboard.Refresh.allCases.map(\.title)).count == Dashboard.Refresh.allCases.count)
    #expect(DashboardWidget.Height.allCases.map(\.points) == [150, 260, 380])
    #expect(Set(ChartSpec.Mark.allCases.map(\.title)).count == ChartSpec.Mark.allCases.count)
}

@MainActor
@Test("loading, running and a save problem have their own states", .tags(.snapshot), .spec("DSH-04"))
func dashboardLoadingAndRunning() async throws {
    // Opening: nothing to show yet, and a spinner only after a moment.
    let workspace = WorkspaceModel(connections: [sample], connector: ScriptedDatabaseConnector())
    let dashboards = DashboardsModel(workspace: workspace, library: DashboardLibrary(store: InMemoryDashboards()))
    workspace.selection = .dashboard("x")
    snapshot(
        DashboardDetail(dashboards: dashboards, workspace: workspace), "opening", size: CGSize(width: 600, height: 300))

    let connector = ScriptedDatabaseConnector()
    let running = WorkspaceModel(connections: [sample], connector: connector)
    let widget = DashboardWidget(
        id: "t", title: "Orders", kind: .table(TableSpec()),
        source: DataSource(connection: "Sample", database: "qa_shop", query: "db.orders.find()"), width: 4)
    let model = DashboardModel(
        id: "d", dashboard: Dashboard(title: "Running", widgets: [widget]), workspace: running,
        library: DashboardLibrary(store: InMemoryDashboards()), clock: TestClock(),
        now: { Date(timeIntervalSince1970: 1_800_000_000) })
    connector.holdNextFind()
    model.run()
    try await waitWhile { !connector.isHoldingFind }
    #expect(model.isRunning && model.state(of: widget) == .loading)
    snapshot(DashboardView(model: model, workspace: running), "running", size: CGSize(width: 900, height: 400))
    model.cancel()
    connector.releaseFind()

    // A problem (here: too many widgets) shows as a banner under the bar.
    model.save(DashboardWidget(title: "x", kind: .text(""), source: nil))
    for index in 0..<Dashboard.maxWidgets {
        model.save(DashboardWidget(id: "w\(index)", title: "x", kind: .text(""), source: nil))
    }
    #expect(model.problem?.title == "Too many widgets")
    snapshot(DashboardView(model: model, workspace: running), "problem", size: CGSize(width: 900, height: 260))
}

@MainActor
@Test("every chart kind plots, with series and notes about skipped rows", .tags(.snapshot), .spec("DSH-03"))
func dashboardChartKinds() {
    let times = (0..<6).map { index -> ChartData.Point in
        ChartData.Point(
            label: "t\(index)", date: Date(timeIntervalSince1970: 1_800_000_000 + Double(index) * 3_600),
            y: Double(index * index), series: index.isMultiple(of: 2) ? "even" : "odd")
    }
    let numbers = (0..<6).map { ChartData.Point(label: "\($0)", number: Double($0), y: Double(10 - $0)) }
    let charts: [(ChartData, ChartSpec.Mark)] = [
        (ChartData(kind: .date, points: times, skipped: 2), .line),
        (ChartData(kind: .date, points: times), .area),
        (ChartData(kind: .number, points: numbers, truncated: true), .point),
        (ChartData(kind: .text, points: numbers.map { ChartData.Point(label: $0.label, y: $0.y) }), .bar),
    ]
    let grid = VStack(spacing: Spacing.m) {
        ForEach(Array(charts.enumerated()), id: \.offset) { _, chart in
            WidgetContentView(
                content: .chart(chart.0),
                widget: DashboardWidget(title: "c", kind: .chart(ChartSpec(mark: chart.1, x: "x")), source: nil)
            )
            .frame(height: 180)
        }
        WidgetContentView(
            content: .chart(ChartData(kind: .text, points: [])),
            widget: DashboardWidget(title: "c", kind: .chart(ChartSpec(mark: .bar, x: "x")), source: nil))
        WidgetContentView(
            content: .rows([], truncated: false),
            widget: DashboardWidget(title: "t", kind: .table(TableSpec()), source: nil))
    }
    .padding()
    snapshot(grid, "kinds", size: CGSize(width: 600, height: 900))
}

/// Charts with the pointer over some of their points.
@MainActor
private func hoveredCharts() -> some View {
    let day = 1_800_000_000.0
    let series = (0..<6).map { index -> ChartData.Point in
        ChartData.Point(
            label: "day \(index / 2)", date: Date(timeIntervalSince1970: day + Double(index / 2) * 86_400),
            y: Double(index + 1) * 10, series: index.isMultiple(of: 2) ? "paid" : "refunded")
    }
    let numbers = (0..<5).map { ChartData.Point(label: "\($0 * 10)", number: Double($0) * 10, y: Double(9 - $0)) }
    // Number ranges: columns from zero, one series on top of the other.
    let stacked = ["paid", "refunded"].flatMap { series in
        numbers.map { ChartData.Point(label: $0.label, number: $0.number, y: $0.y, series: series) }
    }
    let slices = [("paid", 60.0), ("new", 30), ("refunded", 10)].map { ChartData.Point(label: $0.0, y: $0.1) }
    let charts: [(data: ChartData, mark: ChartSpec.Mark, hovered: [Int])] = [
        (ChartData(kind: .date, points: series), .line, [2, 3]),
        (ChartData(kind: .text, points: slices), .bar, [1]),
        (ChartData(kind: .number, points: numbers, binSize: 10), .bar, [2]),
        (ChartData(kind: .number, points: stacked, binSize: 10), .bar, [2, 7]),
        (ChartData(kind: .number, points: numbers), .point, [1]),
        (ChartData(kind: .text, points: slices), .pie, [0]),
    ]
    return VStack(spacing: Spacing.m) {
        ForEach(Array(charts.enumerated()), id: \.offset) { _, chart in
            DashboardChart(data: chart.data, mark: chart.mark, hovered: chart.hovered).frame(height: 180)
        }
    }
    .padding()
}

@MainActor
@Test(
    "under the pointer, a chart's points stand out and a popover gives their values; a donut's hole names its slice",
    .tags(.snapshot), .spec("DSH-03"), arguments: SnapshotAppearance.allCases)
func dashboardChartsUnderThePointer(appearance: SnapshotAppearance) {
    snapshot(hoveredCharts(), "hover", appearance, size: CGSize(width: 600, height: 1200))
}

@MainActor
@Test("with agent access on, the dashboard bar shows the agents robot", .tags(.snapshot), .spec("MCP-42"))
func dashboardWithAgents() async throws {
    let (_, model, workspace) = try await demo()
    let name = "bison.tests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name) ?? .standard
    defaults.removePersistentDomain(forName: name)
    let agents = AgentsHost(
        workspace: workspace,
        auditStore: AuditStore(database: try AppDatabase.inMemory(migrations: AuditStore.migrations)),
        keychain: InMemoryKeychainClient(), defaults: defaults, presenter: DenyAllPresenter())
    agents.preferences.isEnabled = true
    await agents.apply()
    #expect(agents.serverURL != nil)
    snapshot(
        DashboardView(model: model, workspace: workspace).environment(agents), "agents",
        size: CGSize(width: 1000, height: 1_000))
    agents.preferences.isEnabled = false
    await agents.apply()
}

@MainActor
@Test("the Dashboard menu follows the open dashboard", .tags(.snapshot), .spec("DSH-06"))
func dashboardMenu() async throws {
    let (dashboards, model, workspace) = try await demo()
    var shown = 0
    let menu = VStack(alignment: .leading) { DashboardCommands(dashboards: dashboards) { shown += 1 } }.padding()
    snapshot(menu, "open", size: CGSize(width: 320, height: 300))
    model.isEditing = true
    snapshot(menu, "editing", size: CGSize(width: 320, height: 300))
    workspace.selection = nil
    await dashboards.openSelection()
    snapshot(menu, "none", size: CGSize(width: 320, height: 300))
    _ = BisonCommands(workspace: workspace, dashboards: dashboards).body
    #expect(shown == 0)
}

/// A builder on the sample orders, started, with `configure` applied and its preview run.
@MainActor
private func builder(_ configure: (WidgetBuilderModel) async -> Void = { _ in }) async throws -> WidgetBuilderModel {
    let workspace = WorkspaceModel(connections: [sample], connector: ScriptedDatabaseConnector())
    var draft = WidgetDraft()
    draft.database = "qa_shop"
    draft.collection = "orders"
    let builder = WidgetBuilderModel(
        draft: draft, workspace: workspace, resolve: { _ in sample.id }, clock: TestClock(),
        now: { Date(timeIntervalSince1970: 1_767_225_600) })
    await builder.start()
    await configure(builder)
    builder.schedulePreview(immediately: true)
    await builder.previewSettled()
    return builder
}

@MainActor
private func snapshotBuilder(
    _ builder: WidgetBuilderModel, _ name: String, _ appearance: SnapshotAppearance = .light,
    tab: BuilderEncodePane.Tab = .encode, testName: String = #function
) {
    snapshot(
        WidgetBuilderSheet(builder: builder, save: {}, cancel: {}, initialTab: tab), name, appearance,
        size: CGSize(width: 1_120, height: 720), testName: testName)
}

@MainActor
@Test(
    "the builder: sampled fields, chart types, channels and a live preview", .tags(.snapshot), .spec("DSH-08"),
    arguments: SnapshotAppearance.allCases)
func widgetBuilder(appearance: SnapshotAppearance) async throws {
    let built = try await builder { builder in
        builder.setCategory("createdAt")
        builder.updateCategory { $0.binning = .period(.hour) }
        builder.addMeasure("total")
        builder.setSeries("status")
    }
    #expect(built.type == .line)
    snapshotBuilder(built, "line", appearance)
}

@MainActor
@Test("filter cards and options, for each kind of field", .tags(.snapshot), .spec("DSH-08"))
func widgetBuilderFiltersAndOptions() async throws {
    let built = try await builder { builder in
        builder.setCategory("status")
        builder.addFilter("status")
        builder.updateFilter(at: 0, .oneOf(["\"paid\"", "\"extra\""]))
        builder.addFilter("total")
        builder.updateFilter(at: 1, .between(min: "10", max: nil))
        builder.addFilter("createdAt")
        builder.addFilter("createdAt")
        builder.updateFilter(at: 3, .between(min: "ISODate(\"2026-01-01T00:00:00Z\")", max: nil))
        builder.addFilter("userEmail")
        builder.updateFilter(at: 4, .contains("user1"))
        builder.addFilter("items")
        builder.type = .pie
    }
    snapshotBuilder(built, "filters", tab: .filter)
    snapshotBuilder(built, "options", tab: .options)
}

@MainActor
@Test("numbers, tables, heatmaps, scatter plots and text in the builder", .tags(.snapshot), .spec("DSH-08"))
func widgetBuilderTypes() async throws {
    let number = try await builder { builder in
        builder.type = .number
        builder.addMeasureOrReplace("total", allowsMany: false)
        builder.draft.unit = "USD"
    }
    snapshotBuilder(number, "number")
    snapshotBuilder(number, "numberOptions", tab: .options)
    let table = try await builder { builder in
        builder.type = .table
        builder.setRawField("userEmail", at: 0)
        builder.setRawField("total", at: 1)
    }
    snapshotBuilder(table, "table")
    let heatmap = try await builder { builder in
        builder.type = .heatmap
        builder.setCategory("status")
        builder.setSeries("items")
        builder.updateSeries { $0.array = .length }
    }
    snapshotBuilder(heatmap, "heatmap")
    let scatter = try await builder { builder in
        builder.type = .scatter
        builder.setRawField("total", at: 0)
        builder.setRawField("createdAt", at: 1)
    }
    snapshotBuilder(scatter, "scatter")
    let text = try await builder { builder in
        builder.type = .text
        builder.draft.text = "**Paid** orders only"
    }
    snapshotBuilder(text, "text")
}

@MainActor
@Test("the builder before a collection is chosen, and in query mode", .tags(.snapshot), .spec("DSH-08"))
func widgetBuilderEmptyAndQuery() async throws {
    let workspace = WorkspaceModel(connections: [sample], connector: ScriptedDatabaseConnector())
    let empty = WidgetBuilderModel(
        draft: WidgetDraft(), workspace: workspace, resolve: { _ in nil }, clock: TestClock())
    await empty.start()
    snapshotBuilder(empty, "empty")

    let query = try await builder { builder in
        builder.setCategory("status")
        builder.convertToQuery()
    }
    #expect(!query.draft.isBuilt)
    snapshotBuilder(query, "query")
    for kind in [WidgetType.table, .number] {
        query.type = kind
        snapshotBuilder(query, "query-\(kind.rawValue)")
    }
}

@MainActor
@Test("builder titles for every type, binning, array choice, aggregate, sort and filter", .spec("DSH-08"))
func widgetBuilderTitles() {
    #expect(Set(WidgetType.allCases.map(\.title)).count == WidgetType.allCases.count)
    #expect(Set(WidgetType.allCases.map(\.symbol)).count == WidgetType.allCases.count)
    #expect(Set(ChartSpec.Mark.allCases.map(\.title)).count == ChartSpec.Mark.allCases.count)
    let binnings: [ChartBinning] =
        [.none, .number(10)] + DatePeriod.allCases.map(ChartBinning.period)
        + DateCycle.allCases.map(ChartBinning.cyclic)
    #expect(Set(binnings.map(\.title)).count == binnings.count)
    #expect(Set(DatePeriod.allCases.map(\.plural)).count == DatePeriod.allCases.count)
    let arrays: [ArrayReduction] = [.none, .unwind, .length, .element(0), .element(-1), .element(2)]
    #expect(Set(arrays.map(\.title)).count == arrays.count)
    #expect(Set(ChartMeasure.Aggregate.allCases.map(\.title)).count == ChartMeasure.Aggregate.allCases.count)
    #expect(Set(ChartSort.allCases.map(\.title)).count == ChartSort.allCases.count)
    let conditions: [ChartFilter.Condition] = [
        .oneOf([]), .noneOf([]), .between(min: nil, max: nil), .last(1, .day), .exists(true), .exists(false),
        .contains(""),
    ]
    #expect(Set(conditions.map(\.title)).count == conditions.count)
    let kinds: [FieldKind] = [.number, .date, .string, .bool, .objectId, .array, .document, .other]
    #expect(Set(kinds.map(\.symbol)).count == kinds.count)
}

@MainActor
@Test(
    "the builder's menus offer fields with their types, groupings, values and filter conditions", .tags(.snapshot),
    .spec("DSH-08"))
func widgetBuilderMenus() async throws {
    let built = try await builder()
    var chosen: [String] = []
    var binning = ChartBinning.period(.month)
    let conditions = FieldKind.allCasesForTests.map { ConditionOptions.conditions(for: $0) }
    // Numbers:
    #expect(conditions[0].map(\.title) == ["Between", "Is Any Of", "Exists", "Doesn't Exist"])
    #expect(conditions[1].first == .last(30, .day))  // dates
    #expect(conditions.last?.count == 2)  // other: exists only
    let menus = VStack(alignment: .leading, spacing: Spacing.s) {
        FieldMenuItems(fields: Array((built.schema.value?.fields ?? []).prefix(4))) { chosen.append($0) }
        FieldMenuItems(fields: []) { chosen.append($0) }
        OptionPicker(
            title: "Group", selection: Binding(get: { binning }, set: { binning = $0 }),
            options: built.binnings(for: "createdAt"), label: \.title)
        OptionPicker(
            title: "Array", selection: .constant(ArrayReduction.unwind), options: ArrayReduction.choices,
            label: \.title)
        ConditionOptions(kind: .string) { _ in }
    }
    .padding()
    snapshot(menus, "menus", size: CGSize(width: 360, height: 820))
    FieldDrop { chosen.append($0) }.action("status")
    #expect(chosen == ["status"])
}

extension FieldKind {
    static let allCasesForTests: [FieldKind] = [.number, .date, .string, .bool, .objectId, .array, .document, .other]
}

@MainActor
@Test("more builder states: donut, grouped table, missing fields, a failed preview", .tags(.snapshot), .spec("DSH-08"))
func widgetBuilderMoreStates() async throws {
    let donut = try await builder { builder in
        builder.type = .pie
        builder.setCategory("status")
    }
    snapshotBuilder(donut, "donut")
    let grouped = try await builder { builder in
        builder.type = .table
        builder.setCategory("status")
        builder.setSeries("createdAt")
        builder.addMeasure()
        builder.draft.chart.measures.append(ChartMeasure(aggregate: .sum))
    }
    #expect(grouped.problem == "Choose the field to sum.")
    snapshotBuilder(grouped, "groupedTable")
    let empty = try await builder { builder in builder.setCategory("status") }
    #expect(empty.draft.chart.measures.isEmpty)
    snapshotBuilder(empty, "countOnly")

    let connector = ScriptedDatabaseConnector()
    connector.failAggregate(with: Problem(title: "Boom", message: "The server said no."))
    let workspace = WorkspaceModel(connections: [sample], connector: connector)
    var draft = WidgetDraft()
    draft.database = "qa_shop"
    draft.collection = "users"
    let failing = WidgetBuilderModel(
        draft: draft, workspace: workspace, resolve: { _ in sample.id }, clock: TestClock())
    await failing.start()
    failing.setCategory("plan")
    failing.addFilter("plan")
    failing.updateFilter(at: 0, .noneOf(["\"free\""]))
    failing.schedulePreview(immediately: true)
    await failing.previewSettled()
    #expect(failing.preview == .failed(Problem(title: "Boom", message: "The server said no.")))
    #expect(failing.fields.contains { $0.presence < 0.995 })  // legacyField is on some users only
    snapshotBuilder(failing, "failed")
    snapshotBuilder(failing, "noneOf", tab: .filter)
}

@MainActor
@Test("date range bounds are exact ISODate literals")
func widgetBuilderDateLiterals() throws {
    let date = Date(timeIntervalSince1970: 1_767_225_600.25)
    let literal = DateRange.literal(date)
    #expect(literal == "ISODate(\"2026-01-01T00:00:00.250Z\")")
    #expect(DateRange.date(literal) == date)
    #expect(DateRange.date("'nope'") == nil)
    #expect(FilterCard.display("\"paid\"") == "paid" && FilterCard.display("42") == "42")
}

@MainActor
@Test(
    "the + menu creates connections, dashboards and queries; folder commands follow the folder", .tags(.snapshot),
    .spec("DSH-01"))
func newItemMenu() async throws {
    let (dashboards, _, workspace) = try await demo()
    let builder = QueryBuilderModel(workspace: workspace, store: InMemorySavedQueries())
    let root = FileManager.default.temporaryDirectory.appending(path: "bison-new-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let onDisk = DashboardsModel(
        workspace: workspace,
        library: DashboardLibrary(
            settingsURL: root.appending(path: "Dashboards.json"), defaultFolder: root.appending(path: "Dashboards"),
            usesTrash: false))
    try FileManager.default.createDirectory(at: root.appending(path: "repo"), withIntermediateDirectories: true)
    await onDisk.useFolder(root.appending(path: "repo"))
    let menus = VStack(alignment: .leading, spacing: Spacing.s) {
        NewItemCommands(model: workspace, queryBuilder: builder, dashboards: dashboards)
        Divider()
        NewItemCommands(model: workspace)  // hosts without dashboards or a builder offer connections only
        Divider()
        DashboardFolderCommands(dashboards: dashboards)  // in memory: no folder to show
        Divider()
        DashboardFolderCommands(dashboards: onDisk)  // a chosen folder: can go back to Bison's
    }
    .padding()
    snapshot(menus, "menus", size: CGSize(width: 320, height: 420))
    #expect(!dashboards.isChoosingFolder)
    dashboards.isChoosingFolder = true
    #expect(dashboards.isChoosingFolder)
}
@MainActor
@Test("dashboard tables copy exact values, and their TSV defuses spreadsheet formulas", .spec("DOC-06", "DSH-03"))
func dashboardTableCopiesExactly() throws {
    let price = try #require(Decimal128("0.10"))
    let rows: [BSONDocument] = [
        [
            "name": "=HYPERLINK(\"https://example.com\")", "n": .int64(9_007_199_254_740_993),
            "price": .decimal128(price),
        ],
        ["name": "plain", "n": .int64(1), "price": .decimal128(price)],
    ]
    let shell = WidgetTable.copyText([0], of: rows)
    #expect(shell == DocumentCopyFormat.shell.render([rows[0]]))
    #expect(shell.contains("9007199254740993") && shell.contains("0.10"))
    #expect(WidgetTable.copyText([7], of: rows).isEmpty)

    let pasteboard = NSPasteboard(name: NSPasteboard.Name("bison.tests.\(UUID().uuidString)"))
    defer { pasteboard.releaseGlobally() }
    let menu = WidgetTable.menu(for: [0, 1], rows: rows, pasteboard: pasteboard)
    #expect(menu.map(\.title) == DocumentCopyFormat.allCases.map { "Copy as \($0.title)" })
    for (item, format) in zip(menu, DocumentCopyFormat.allCases) {
        item.action([0, 1])
        #expect(pasteboard.string(forType: .string) == format.render(rows))
    }
    let tsv = DocumentCopyFormat.tsv.render(rows)
    #expect(tsv.contains("'=HYPERLINK") && tsv.contains("9007199254740993"))
}

// QA F-M12-3: ⌘C on a dashboard-table cell copied the TSV form ('=1+1) where the Documents grid copies shell syntax.
@Test("⌘C on one cell copies its value as shell syntax, in results and dashboard tables alike", .spec("DOC-06"))
func cellCopiesShellSyntax() {
    let rows: [BSONDocument] = [["formula": "=1+1", "n": .int64(5)]]
    #expect(AggregationView.copyCell(GridCellRef(row: 0, column: "formula"), of: rows) == #""=1+1""#)
    #expect(
        AggregationView.copyCell(GridCellRef(row: 0, column: "n"), of: rows) == ShellSyntax.render(BSONValue.int64(5)))
    #expect(AggregationView.copyCell(GridCellRef(row: 3, column: "n"), of: rows).isEmpty)
    #expect(AggregationView.copyCell(GridCellRef(row: 0, column: "missing"), of: rows).isEmpty)
}

// QA F-M12-6: chart marks carried only their category, and a metric was an unnamed number.
@MainActor
@Test("chart marks and metrics read their label and value to VoiceOver", .spec("DSH-03"), .timeLimit(.minutes(3)))
func chartAccessibility() async {
    let data = ChartData(kind: .text, points: [.init(label: "paid", y: 3), .init(label: "new", y: 7)])
    let chart = await hostView(DashboardChart(data: data, mark: .bar), size: CGSize(width: 300, height: 200))
    let elements = hostedElements(in: chart)
    #expect(elements.contains { $0.label == "paid: 3" } && elements.contains { $0.label == "new: 7" })
    let metric = await hostView(
        WidgetContentView(
            content: .metric(MetricValue(text: "100,000", unit: "USD")),
            widget: DashboardWidget(id: "m", title: "Revenue", kind: .metric(MetricSpec()), source: nil)),
        size: CGSize(width: 300, height: 120))
    #expect(hostedElements(in: metric).contains { $0.label == "Revenue: 100,000 USD" })
}
