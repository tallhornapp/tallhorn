import BSONCore
import BisonDomain
import BisonMCP
import BisonTestSupport
import Foundation
import SuiteCore
import SuiteTestSupport
import Synchronization
import Testing

@testable import BisonFeatures

private func temporaryDirectory() -> URL {
    FileManager.default.temporaryDirectory.appending(
        path: "bison-dash-\(UUID().uuidString)", directoryHint: .isDirectory)
}

private func source(
    _ query: String, alias: String = "Sample", collection: String? = "orders", limit: Int = DataSource.defaultLimit
) -> DataSource {
    DataSource(connection: alias, database: "qa_shop", collection: collection, query: query, limit: limit)
}

private let sample = ConnectionProfile(name: "Sample", uri: "mongodb://sample")
private let production = ConnectionProfile(name: "Prod", uri: "mongodb://prod", environment: .production)

/// A dashboard model on the sample data, with an in-memory library.
@MainActor
private func makeModel(
    _ widgets: [DashboardWidget], store: InMemoryDashboards = InMemoryDashboards(), clock: TestClock = TestClock(),
    connector: ScriptedDatabaseConnector = ScriptedDatabaseConnector()
) async throws -> (DashboardModel, WorkspaceModel, DashboardLibrary) {
    let workspace = WorkspaceModel(connections: [sample, production], connector: connector)
    let library = DashboardLibrary(store: store)
    let dashboard = Dashboard(title: "Shop", widgets: widgets)
    try await store.save(dashboard, id: "shop")
    let model = DashboardModel(id: "shop", dashboard: dashboard, workspace: workspace, library: library, clock: clock)
    return (model, workspace, library)
}

// MARK: - Files (DSH-01)

@Test(
    "dashboards are .dashboard.json files: listed by title, created uniquely, unchanged saves don't touch the file",
    .spec("DSH-01"))
func folderStore() async throws {
    let folder = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = FolderDashboardStore(folder: folder, usesTrash: false)
    #expect(try await store.list().isEmpty)  // the folder doesn't exist yet

    let id = try await store.create(Dashboard(title: "Orders / Q3"))
    #expect(id == "Orders  Q3")
    let file = folder.appending(path: "Orders  Q3.dashboard.json")
    #expect(FileManager.default.fileExists(atPath: file.path))
    #expect(try await store.create(Dashboard(title: "Orders / Q3")) == "Orders  Q3 2")

    // Saving the same dashboard again leaves the file alone (no churn in git).
    let before = try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date
    try await Task.sleep(for: .milliseconds(20))  // file times have a coarse resolution
    try await store.save(try await store.load(id), id: id)
    #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date == before)

    // Other files are ignored; unreadable dashboards are listed with their problem.
    try Data("notes".utf8).write(to: folder.appending(path: "README.md"))
    try Data("{}".utf8).write(to: folder.appending(path: "Broken.dashboard.json"))
    let list = try await store.list()
    #expect(list.map(\.id) == ["Broken", "Orders  Q3", "Orders  Q3 2"])
    #expect(list.first?.problem != nil)
    await #expect(throws: DashboardFileError.self) { try await store.load("Broken") }

    // Ids are file names: nothing outside the folder can be named.
    for bad in ["../x", "a/b", ".hidden", ""] {
        await #expect(throws: (any Error).self) { try await store.load(bad) }
    }
    try await store.delete(id)
    #expect(!FileManager.default.fileExists(atPath: file.path))
}

@Test(
    "creating a dashboard never writes over another whose name the file system takes for the same",
    .spec("DSH-01", "DSH-07"))
func creatingNeverOverwrites() async throws {
    let folder = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = FolderDashboardStore(folder: folder, usesTrash: false)
    var originals: [String: Data] = [:]
    for title in ["Ops", "Sales", "Straße", "Finance"] {
        let id = try await store.create(Dashboard(title: title, widgets: [notes]))
        originals[id] = try Data(contentsOf: folder.appending(path: "\(id).dashboard.json"))
    }
    // A case-insensitive volume (the Mac's default) takes "Opſ" for "Ops", "ſales" for "Sales", "Strasse" for
    // "Straße" and "ﬁnance" for "Finance": an agent can choose any of these titles.
    var created: Set<String> = []
    for title in ["Opſ", "ſales", "Strasse", "ﬁnance"] {
        created.insert(try await store.create(Dashboard(title: title)))
    }
    for (id, bytes) in originals {
        #expect(try Data(contentsOf: folder.appending(path: "\(id).dashboard.json")) == bytes, "\(id)")
    }
    #expect(created.isDisjoint(with: originals.keys) && created.count == 4)
    #expect(Set(try await store.list().map(\.id)).count == 8)
}

@Test("the library remembers the chosen folder and alias bindings in a local settings file", .spec("DSH-01", "DSH-02"))
func libraryPersistsSettings() async throws {
    let root = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let settings = root.appending(path: "Dashboards.json")
    let defaultFolder = root.appending(path: "Dashboards", directoryHint: .isDirectory)
    let repo = root.appending(path: "repo/dashboards", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)

    let library = DashboardLibrary(settingsURL: settings, defaultFolder: defaultFolder, usesTrash: false)
    await library.ready()
    #expect(library.folder == defaultFolder && library.isDefaultFolder)
    try await library.useFolder(repo)
    let connection = UUID()
    try await library.bind("orders-prod", to: connection)
    _ = try await library.store.create(Dashboard(title: "Team"))

    let reopened = DashboardLibrary(settingsURL: settings, defaultFolder: defaultFolder, usesTrash: false)
    await reopened.ready()
    #expect(reopened.folder?.standardizedFileURL.path == repo.standardizedFileURL.path)
    #expect(!reopened.isDefaultFolder)
    #expect(reopened.bindings.connections == ["orders-prod": connection])
    #expect(try await reopened.store.list().map(\.title) == ["Team"])

    try await reopened.useDefaultFolder()
    let reset = DashboardLibrary(settingsURL: settings, defaultFolder: defaultFolder, usesTrash: false)
    await reset.ready()
    #expect(reset.isDefaultFolder && reset.bindings.connections == ["orders-prod": connection])

    // A damaged settings file is ignored rather than fatal.
    try Data("{".utf8).write(to: settings)
    let damaged = DashboardLibrary(settingsURL: settings, defaultFolder: defaultFolder)
    await damaged.ready()
    #expect(damaged.isDefaultFolder && damaged.bindings.connections.isEmpty)
    // In-memory libraries write nothing.
    let memory = DashboardLibrary(store: InMemoryDashboards())
    try await memory.useFolder(repo)
    try await memory.useDefaultFolder()
    try await memory.bind("x", to: connection)
    #expect(memory.folder == nil && memory.bindings.connections == ["x": connection])
}

// MARK: - Running (DSH-03, DSH-04)

@Test(
    "widgets run their queries: metrics count, charts count per value and tables keep chosen columns",
    .spec("DSH-03", "DSH-04"))
func dashboardRunsWidgets() async throws {
    let (model, _, _) = try await makeModel([
        DashboardWidget(
            id: "m", title: "Paid", kind: .metric(MetricSpec()),
            source: source("db.orders.countDocuments({ status: 'paid' })")),
        DashboardWidget(
            id: "c", title: "Status", kind: .chart(ChartSpec(mark: .bar, x: "status")),
            source: source("db.orders.find({}, { status: 1 })", limit: DataSource.maxLimit)),
        DashboardWidget(
            id: "t", title: "Latest", kind: .table(TableSpec(columns: ["status", "total"])),
            source: DataSource(connection: "sample", database: "qa_shop", query: "db.orders.find().limit(3)", limit: 2)),
        DashboardWidget(id: "n", title: "Notes", kind: .text("hi"), source: nil),
    ])
    await model.runAndWait()
    #expect(
        model.state(of: model.dashboard.widgets[0]) == .loaded(.metric(MetricValue(text: 48.formatted(), unit: nil))))
    guard case .loaded(.chart(let chart)) = model.state(of: model.dashboard.widgets[1]) else {
        Issue.record("expected a chart, got \(model.state(of: model.dashboard.widgets[1]))")
        return
    }
    #expect(chart.points.map(\.label) == ["new", "paid", "shipped", "failed", "refunded"])
    #expect(chart.points.reduce(0) { $0 + $1.y } == 240)
    guard case .loaded(.rows(let rows, let truncated)) = model.state(of: model.dashboard.widgets[2]) else {
        Issue.record("expected rows")
        return
    }
    #expect(rows.count == 2 && truncated)
    #expect(rows.first?.map(\.key) == ["status", "total"])
    #expect(model.state(of: model.dashboard.widgets[3]) == .idle)  // text runs nothing
    #expect(model.lastRefreshed != nil && !model.isRunning)
}

@Test("unknown aliases ask for a connection, and the choice is remembered", .spec("DSH-02"))
func dashboardBindsAliases() async throws {
    let widget = DashboardWidget(
        id: "m", title: "Count", kind: .metric(MetricSpec()),
        source: source("db.orders.countDocuments({})", alias: "shop-db"))
    let (model, _, library) = try await makeModel([widget])
    await model.runAndWait()
    #expect(model.state(of: widget) == .needsConnection(alias: "shop-db"))
    await model.bind("shop-db", to: sample.id)
    await model.runAndWait([widget.id])
    #expect(library.bindings.connections["shop-db"] == sample.id)
    #expect(model.resolvedConnection(widget) == sample.id)
    #expect(model.state(of: widget) == .loaded(.metric(MetricValue(text: 240.formatted(), unit: nil))))
}

@Test("production widgets run right away, like any other", .spec("DSH-05"))
func dashboardProductionRunsAtOnce() async throws {
    let widget = DashboardWidget(
        id: "p", title: "Prod", kind: .metric(MetricSpec()),
        source: source("db.orders.countDocuments({})", alias: "Prod"))
    let (model, _, _) = try await makeModel([widget])
    await model.runAndWait()
    guard case .loaded = model.state(of: widget) else {
        Issue.record("expected a result, got \(model.state(of: widget))")
        return
    }
}

@Test(
    "shared queries can't write, run JavaScript or leave out their collection", .spec("DSH-05"),
    arguments: [
        ("db.orders.deleteMany({})", "The query isn't valid"),
        ("db.orders.aggregate([{ $out: 'copy' }])", "Dashboards only read"),
        ("db.orders.find({ $where: 'sleep(100)' })", "Not allowed in dashboards"),
        ("db.orders.aggregate([{ $group: { _id: 1, x: { $accumulator: {} } } }])", "Not allowed in dashboards"),
        ("{ status: 'paid' }", "No collection"),
        ("db.orders.find(", "The query isn't valid"),
    ])
func dashboardRefusals(query: String, title: String) async throws {
    let widget = DashboardWidget(
        id: "x", title: "X", kind: .table(TableSpec()), source: source(query, collection: nil))
    let connector = ScriptedDatabaseConnector()
    let (model, _, _) = try await makeModel([widget], connector: connector)
    await model.runAndWait()
    // Refused, not failed: running it again can't help, editing it can (QA F-M12-4).
    guard case .refused(let problem) = model.state(of: widget) else {
        Issue.record("expected a refusal, got \(model.state(of: widget))")
        return
    }
    #expect(problem.title == title)
    #expect(connector.calls.finds.isEmpty && connector.calls.aggregates.isEmpty)
}

@Test("connection failures and query errors show on the widget", .spec("DSH-04"))
func dashboardFailures() async throws {
    let connector = ScriptedDatabaseConnector()
    connector.failFind(with: Problem(title: "Boom", message: "nope"))
    let widget = DashboardWidget(id: "t", title: "T", kind: .table(TableSpec()), source: source("db.orders.find()"))
    let (model, _, _) = try await makeModel([widget], connector: connector)
    await model.runAndWait()
    #expect(model.state(of: widget) == .failed(Problem(title: "Boom", message: "nope")))

    let down = ScriptedDatabaseConnector()
    down.failConnect(with: Problem(title: "Can't reach sample", message: "down"))
    let (offline, _, _) = try await makeModel([widget], connector: down)
    await offline.runAndWait()
    #expect(offline.state(of: widget) == .failed(Problem(title: "Can't reach sample", message: "down")))
}

@Test("cancelling stops a run; refresh re-runs on the dashboard's interval", .spec("DSH-04"))
func dashboardCancelAndRefresh() async throws {
    let connector = ScriptedDatabaseConnector()
    let clock = TestClock()
    let widget = DashboardWidget(id: "t", title: "T", kind: .table(TableSpec()), source: source("db.orders.find()"))
    let (model, _, _) = try await makeModel([widget], clock: clock, connector: connector)
    connector.holdNextFind()
    model.run()
    try await waitWhile { !connector.isHoldingFind }
    #expect(model.isRunning && model.state(of: widget) == .loading)
    model.cancel()
    connector.releaseFind()
    #expect(!model.isRunning && model.state(of: widget) == .cancelled)

    // Off: autoRefresh returns at once.
    await model.autoRefresh()
    model.setRefresh(.oneMinute)
    let refreshing = Task { await model.autoRefresh() }
    await clock.waitForSleepers()
    let before = connector.calls.finds.count
    clock.advance(by: .seconds(60))
    try await waitWhile { connector.calls.finds.count == before }
    await clock.waitForSleepers()
    refreshing.cancel()
    await refreshing.value
    #expect(connector.calls.finds.count == before + 1)
}

// MARK: - Editing (DSH-06)

@Test("edits save to the file and undo restores them", .spec("DSH-06"))
func dashboardEditing() async throws {
    let store = InMemoryDashboards()
    let (model, _, _) = try await makeModel([], store: store)
    let undo = UndoManager()
    model.undoManager = undo

    model.setTitle("  Revenue  ")
    model.setTitle("   ")  // ignored
    let metric = DashboardWidget(
        id: "m", title: "Paid", kind: .metric(MetricSpec()), source: source("db.orders.countDocuments({})"))
    let notes = DashboardWidget(id: "n", title: "Notes", kind: .text("x"), source: nil)
    for widget in [metric, notes] { model.save(widget) }
    await model.runAndWait([metric.id])
    #expect(model.dashboard.title == "Revenue")
    #expect(model.dashboard.widgets.map(\.id) == ["m", "n"])
    model.move("n", by: -1)
    model.move("n", by: -5)  // already first
    #expect(model.dashboard.widgets.map(\.id) == ["n", "m"])
    var edited = metric
    edited.title = "Paid orders"
    model.save(edited)
    model.setRefresh(.fiveMinutes)
    model.remove("n")
    await model.flush()
    let saved = try await store.load("shop")
    #expect(saved.title == "Revenue" && saved.refresh == .fiveMinutes)
    #expect(saved.widgets.map(\.title) == ["Paid orders"])

    // Undo walks back through the edits (one group here: nothing ends the event), and the file follows.
    #expect(undo.undoActionName == "Remove Widget")
    while undo.canUndo { undo.undo() }
    await model.flush()
    #expect(model.dashboard == Dashboard(title: "Shop"))
    #expect(try await store.load("shop") == Dashboard(title: "Shop"))
    #expect(undo.canRedo)
}

@Test("a dashboard holds at most 50 widgets", .spec("DSH-06"))
func dashboardWidgetLimit() async throws {
    let widgets = (0..<Dashboard.maxWidgets).map {
        DashboardWidget(id: "w\($0)", title: "\($0)", kind: .text(""), source: nil)
    }
    let (model, _, _) = try await makeModel(widgets)
    model.save(DashboardWidget(title: "one more", kind: .text(""), source: nil))
    #expect(model.dashboard.widgets.count == Dashboard.maxWidgets)
    #expect(model.problem?.title == "Too many widgets")
    model.dismissProblem()
    #expect(model.problem == nil)
}

// MARK: - The Dashboards list (DSH-01, DSH-06)

@Test("the sidebar list creates, opens, duplicates and deletes dashboards", .spec("DSH-01", "DSH-06"))
func dashboardsList() async throws {
    let store = InMemoryDashboards(DashboardLibrary.demoDashboards)
    let workspace = WorkspaceModel(connections: [sample], connector: ScriptedDatabaseConnector())
    let dashboards = DashboardsModel(workspace: workspace, library: DashboardLibrary(store: store))
    #expect(dashboards.folderPath == nil)
    await dashboards.reload()
    #expect(dashboards.summaries.map(\.title) == ["Shop Overview"])

    workspace.selection = .dashboard("Shop Overview")
    await dashboards.openSelection()
    let shop = try #require(dashboards.current)
    #expect(dashboards.selectedID == "Shop Overview" && shop.id == "Shop Overview")
    await dashboards.openSelection()  // same selection keeps the open model
    #expect(dashboards.current === shop)

    let id = try #require(await dashboards.create())
    #expect(workspace.selection == .dashboard(id) && dashboards.current?.isEditing == true)
    await dashboards.duplicate("Shop Overview")
    #expect(dashboards.summaries.map(\.title) == ["New Dashboard", "Shop Overview", "Shop Overview Copy"])
    #expect(dashboards.current?.dashboard.title == "Shop Overview Copy")
    await dashboards.delete("Shop Overview Copy")
    #expect(workspace.selection == nil && dashboards.current == nil)
    #expect(dashboards.summaries.count == 2)

    workspace.selection = .dashboard("missing")
    await dashboards.openSelection()
    #expect(dashboards.current == nil && dashboards.openProblem != nil)
    workspace.selection = .queryBuilder
    await dashboards.openSelection()
    #expect(dashboards.openProblem == nil)
}

@Test("switching folders shows that folder's dashboards", .spec("DSH-01"))
func dashboardsSwitchFolder() async throws {
    let root = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let repo = root.appending(path: "repo", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
    try DashboardFile.encode(Dashboard(title: "Team KPIs")).write(to: repo.appending(path: "kpis.dashboard.json"))
    let library = DashboardLibrary(
        settingsURL: root.appending(path: "Dashboards.json"),
        defaultFolder: root.appending(path: "Dashboards", directoryHint: .isDirectory), usesTrash: false)
    let workspace = WorkspaceModel(connections: [sample], connector: ScriptedDatabaseConnector())
    let dashboards = DashboardsModel(workspace: workspace, library: library)
    await dashboards.reload()
    #expect(dashboards.summaries.isEmpty)
    await dashboards.useFolder(repo)
    #expect(dashboards.summaries.map(\.title) == ["Team KPIs"])
    #expect(dashboards.folderPath?.hasSuffix("repo") == true)
    await dashboards.useDefaultFolder()
    #expect(dashboards.summaries.isEmpty)
}

// MARK: - Widget editor (DSH-06)

@Test("the widget editor validates in form order and builds the widget", .spec("DSH-06"))
func widgetDraftValidation() throws {
    var draft = WidgetDraft()
    #expect(draft.isNew && draft.isBuilt && draft.kind == .chart && draft.widget == nil)
    draft.isBuilt = false  // typing the query
    #expect(draft.problem == "Give the widget a title.")
    draft.title = " Orders "
    #expect(draft.problem == "Choose a connection.")
    draft.connection = "Sample"
    #expect(draft.problem == "Enter a database.")
    draft.database = "qa_shop"
    #expect(draft.problem == "Write a query.")
    draft.query = "{ status: 'paid' }"
    #expect(draft.problem?.hasPrefix("Enter a collection") == true)
    draft.query = "db.orders.find({ status: 'paid' )"
    #expect(draft.problem != nil)
    draft.query = "db.orders.find({ status: 'paid' })"
    #expect(draft.problem == "Choose the field for the x axis.")
    draft.mark = .pie
    #expect(draft.problem == "Choose the field for the slices.")
    draft.x = " status "
    draft.series = "ignored for pie"
    let pie = try #require(draft.widget)
    #expect(pie.title == "Orders" && pie.kind == .chart(ChartSpec(mark: .pie, x: "status")))
    #expect(pie.source == DataSource(connection: "Sample", database: "qa_shop", query: draft.query))

    draft.kind = .table
    draft.columns = "a, b.c, ,"
    #expect(draft.widget?.kind == .table(TableSpec(columns: ["a", "b.c"])))
    draft.kind = .metric
    draft.unit = "orders"
    #expect(draft.widget?.kind == .metric(MetricSpec(unit: "orders")))
    draft.kind = .text
    draft.connection = ""
    draft.text = "**hi**"
    let text = try #require(draft.widget)
    #expect(text.kind == .text("**hi**") && text.source == nil)
}

@Test("built widgets need a collection and the channels their type plots", .spec("DSH-08"))
func widgetDraftBuiltValidation() throws {
    var draft = WidgetDraft()
    draft.title = "Built"
    draft.connection = "Sample"
    draft.database = "qa_shop"
    #expect(draft.problem == "Choose a collection.")
    draft.collection = "orders"
    #expect(draft.problem == "Choose the field for the x axis.")
    draft.mark = .pie
    #expect(draft.problem == "Choose the field for the slices.")
    draft.mark = .heatmap
    #expect(draft.problem == "Choose the field for the columns.")
    draft.chart.dimension = ChartDimension(field: "status")
    #expect(draft.problem == "Choose the field for the rows.")
    draft.chart.series = ChartDimension(field: "createdAt", binning: .period(.day))
    draft.chart.measures = [ChartMeasure(aggregate: .sum), ChartMeasure()]
    #expect(draft.problem == "Choose the field to sum.")
    draft.chart.measures = [ChartMeasure(field: "total", aggregate: .sum), ChartMeasure()]
    let heatmap = try #require(draft.widget)
    #expect(heatmap.source?.chart?.measures.count == 1)  // heatmaps color by one value
    #expect(heatmap.source?.query == "" && heatmap.kind == .chart(ChartSpec(mark: .heatmap, x: "")))
    draft.mark = .point
    #expect(draft.problem == "Choose the fields for the x and y axes.")
    draft.chart.fields = ["total", "createdAt", "extra"]
    #expect(draft.widget?.source?.chart == ChartQuery(fields: ["total", "createdAt"]))
    draft.kind = .metric
    draft.unit = "USD"
    let metric = try #require(draft.widget)
    #expect(metric.source?.chart?.dimension == nil && metric.source?.chart?.measures.count == 1)
    #expect(metric.kind == .metric(MetricSpec(unit: "USD")))
    draft.kind = .table
    draft.chart = ChartQuery(dimension: ChartDimension(field: ""), fields: ["a"])
    #expect(draft.widget?.source?.chart == ChartQuery(fields: ["a"]))
    #expect(draft.widget?.kind == .table(TableSpec()))
    // Editing a built widget keeps it built.
    #expect(WidgetDraft(editing: metric).isBuilt)
}

@Test("editing a widget round-trips every field, and new widgets start from the last one's source", .spec("DSH-06"))
func widgetDraftRoundTrip() {
    let widgets = [
        DashboardWidget(
            title: "Chart", kind: .chart(ChartSpec(mark: .line, x: "t", y: "v", series: "s")),
            source: DataSource(connection: "A", database: "d", collection: "c", query: "db.c.find()", limit: 500),
            width: 3, height: .large),
        DashboardWidget(
            title: "Table", kind: .table(TableSpec(columns: ["a", "b"])), source: source("db.orders.find()")),
        DashboardWidget(
            title: "Metric", kind: .metric(MetricSpec(field: "n", unit: "u")), source: source("db.orders.find()")),
        DashboardWidget(title: "Text", kind: .text("x"), source: nil, width: 1, height: .small),
    ]
    for widget in widgets {
        let draft = WidgetDraft(editing: widget)
        #expect(!draft.isNew && draft.widget == widget)
    }
    let next = WidgetDraft(after: widgets[0])
    #expect(next.connection == "A" && next.database == "d" && next.collection == "c" && next.query.isEmpty)
    #expect(WidgetDraft.Kind.allCases.map(\.title) == ["Chart", "Table", "Number", "Text"])
}

@Test("the builder opens for new and existing widgets and saves only complete ones", .spec("DSH-06", "DSH-08"))
func dashboardDraftFlow() async throws {
    let text = DashboardWidget(id: "n", title: "Notes", kind: .text("x"), source: nil)
    let (model, _, library) = try await makeModel([text])
    model.beginAddingWidget()
    let builder = try #require(model.builder)
    #expect(model.isEditing && builder.draft.isNew && builder.draft.isBuilt)
    #expect(builder.connectionID == sample.id && builder.draft.connection == "Sample")  // the first connection
    builder.draft.database = ""
    #expect(await model.commitDraft() == false)  // no database yet
    builder.draft.title = "More"
    builder.draft.kind = .text
    #expect(await model.commitDraft())
    #expect(model.builder == nil && model.dashboard.widgets.map(\.title) == ["Notes", "More"])

    // A built widget saves its build, and binds its connection.
    model.beginAddingWidget()
    let chart = try #require(model.builder)
    await chart.chooseConnection(production.id)
    await chart.chooseDatabase("qa_shop")
    await chart.chooseCollection("orders")
    chart.setCategory("status")
    #expect(await model.commitDraft())
    let saved = try #require(model.dashboard.widgets.last)
    #expect(saved.title == "Count by status")  // the suggested title
    #expect(saved.source?.chart?.dimension?.field == "status" && saved.source?.connection == "Prod")
    #expect(library.bindings.resolve("Prod", among: [(production.id, "Prod")]) == production.id)

    model.beginEditing("n")
    #expect(model.builder?.draft.id == "n" && model.builder?.draft.isNew == false)
    model.beginEditing("missing")
    #expect(model.builder?.draft.id == "n")
    model.cancelDraft()
    #expect(model.builder == nil)
}

/// Every call fails (disk errors, permissions).
private final class FailingDashboards: DashboardStore {
    func list() async throws -> [DashboardSummary] { throw CocoaError(.fileReadNoPermission) }
    func read(_ id: String) async throws -> (dashboard: Dashboard, revision: DashboardRevision) {
        throw CocoaError(.fileReadNoPermission)
    }
    func save(_ dashboard: Dashboard, id: String, replacing expected: DashboardRevision?) async throws
        -> DashboardRevision
    { throw CocoaError(.fileWriteNoPermission) }
    func create(_ dashboard: Dashboard) async throws -> String { throw CocoaError(.fileWriteNoPermission) }
    func delete(_ id: String) async throws { throw CocoaError(.fileWriteNoPermission) }
}

@Test("folder and file failures become problems instead of silent failures", .spec("DSH-01", "DSH-06"))
func dashboardFailuresSurface() async throws {
    let workspace = WorkspaceModel(connections: [sample], connector: ScriptedDatabaseConnector())
    let dashboards = DashboardsModel(workspace: workspace, library: DashboardLibrary(store: FailingDashboards()))
    await dashboards.reload()
    #expect(dashboards.summaries.isEmpty && dashboards.problem?.title == "Couldn't read the dashboards folder")
    dashboards.dismissProblem()
    #expect(await dashboards.create() == nil && dashboards.problem?.title == "Couldn't create the dashboard")
    await dashboards.duplicate("x")
    #expect(dashboards.problem?.title == "Couldn't duplicate the dashboard")
    await dashboards.delete("x")
    #expect(dashboards.problem?.title == "Couldn't delete the dashboard")
    workspace.selection = .dashboard("x")
    await dashboards.openSelection()
    #expect(dashboards.openProblem?.title == "Can't open this dashboard")
    await dashboards.useFolder(from: .failure(CocoaError(.userCancelled)))
    #expect(dashboards.problem?.title == "Couldn't use that folder")
    #expect(dashboards.fileURL(for: "x") == nil)
    dashboards.toggleEditing()  // nothing open: nothing happens

    // Saving an edit to a store that fails says so on the dashboard.
    let model = DashboardModel(
        id: "x", dashboard: Dashboard(title: "X"), workspace: workspace,
        library: DashboardLibrary(store: FailingDashboards()), clock: TestClock())
    model.setTitle("Y")
    await model.flush()
    #expect(model.problem?.title == "Couldn't save the dashboard")

    // Settings that can't be written (the folder is a file): the choice is refused, visibly.
    let root = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let blocker = root.appending(path: "blocker")
    try Data("x".utf8).write(to: blocker)
    let library = DashboardLibrary(
        settingsURL: blocker.appending(path: "Dashboards.json"), defaultFolder: root.appending(path: "Dashboards"),
        usesTrash: false)
    let stuck = DashboardsModel(workspace: workspace, library: library)
    await stuck.useFolder(from: .success(root))
    #expect(stuck.problem?.title == "Couldn't use that folder")
    await stuck.useDefaultFolder()
    #expect(stuck.fileURL(for: "a")?.lastPathComponent == "a.dashboard.json")
    await #expect(throws: (any Error).self) { try await library.bind("a", to: UUID()) }
}

@Test("files that aren't dashboards are listed with why, and big files are refused", .spec("DSH-01"))
func folderStoreOddFiles() async throws {
    let folder = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(
        at: folder.appending(path: "Folder.dashboard.json"), withIntermediateDirectories: true)
    try Data(count: DashboardFile.maxBytes + 1).write(to: folder.appending(path: "Huge.dashboard.json"))
    let store = FolderDashboardStore(folder: folder, usesTrash: false)
    let list = try await store.list()
    #expect(list.map(\.id) == ["Folder", "Huge"])
    #expect(list.allSatisfy { $0.problem != nil })
    #expect(list.last?.problem == "The file is too large to be a dashboard.")
}

@Test(
    "a production widget runs with the others, and one whose alias doesn't resolve asks for its connection",
    .spec("DSH-05", "DSH-02"))
func dashboardProductionAndUnknownAlias() async throws {
    let prod = DashboardWidget(
        id: "p", title: "Prod", kind: .metric(MetricSpec()),
        source: source("db.orders.countDocuments({})", alias: "Prod"))
    let unknown = DashboardWidget(
        id: "u", title: "?", kind: .metric(MetricSpec()), source: source("db.orders.countDocuments({})", alias: "?"))
    let (model, workspace, _) = try await makeModel([prod, unknown])
    await model.runAndWait()
    #expect(model.state(of: unknown) == .needsConnection(alias: "?"))
    guard case .loaded = model.state(of: prod) else {
        Issue.record("expected a result")
        return
    }

    // Toggling edit mode from the menu follows the open dashboard.
    let dashboards = DashboardsModel(
        workspace: workspace, library: DashboardLibrary(store: InMemoryDashboards(["shop": model.dashboard])))
    workspace.selection = .dashboard("shop")
    await dashboards.openSelection()
    dashboards.toggleEditing()
    #expect(dashboards.current?.isEditing == true)
}

// MARK: - Undo after closing (DSH-06)

private let notes = DashboardWidget(id: "n", title: "Notes", kind: .text("x"), source: nil)

/// An undo manager whose groups the test opens and closes (no run loop ends events here).
@MainActor
private func manualUndo() -> UndoManager {
    let undo = UndoManager()
    undo.groupsByEvent = false
    return undo
}

@MainActor
private func grouped(_ undo: UndoManager, _ change: () -> Void) {
    undo.beginUndoGrouping()
    change()
    undo.endUndoGrouping()
}

@Test("Undo after leaving a dashboard never reaches it: its actions go when it closes", .spec("DSH-06"))
func dashboardUndoAfterClosing() async throws {
    let store = InMemoryDashboards(["a": Dashboard(title: "A", widgets: [notes]), "b": Dashboard(title: "B")])
    let workspace = WorkspaceModel(connections: [sample], connector: ScriptedDatabaseConnector())
    let dashboards = DashboardsModel(workspace: workspace, library: DashboardLibrary(store: store))
    let undo = manualUndo()
    dashboards.undoManager = undo
    workspace.selection = .dashboard("a")
    await dashboards.openSelection()
    weak let closed = dashboards.current
    grouped(undo) { dashboards.current?.remove("n") }
    await dashboards.current?.flush()
    await dashboards.current?.settled()
    #expect(undo.canUndo && undo.undoActionName == "Remove Widget")

    // Another dashboard opens (the user, or an agent): the first one's actions go with it.
    workspace.selection = .dashboard("b")
    await dashboards.openSelection()
    #expect(!undo.canUndo)
    #expect(closed == nil)
    if undo.canUndo { undo.undo() }  // what Edit ▸ Undo would do: nothing is left to reach the closed one
    await dashboards.current?.flush()
    #expect(try await store.load("a").widgets.isEmpty)  // the edit stays
    #expect(try await store.load("b") == Dashboard(title: "B"))  // and nothing reached the open one

    // Selecting something else, or deleting the dashboard, does the same.
    grouped(undo) { dashboards.current?.setTitle("B2") }
    await dashboards.current?.flush()
    workspace.selection = .queryBuilder
    await dashboards.openSelection()
    #expect(!undo.canUndo && dashboards.current == nil)
    workspace.selection = .dashboard("b")
    await dashboards.openSelection()
    grouped(undo) { dashboards.current?.setTitle("B3") }
    await dashboards.current?.flush()
    await dashboards.delete("b")
    #expect(!undo.canUndo && dashboards.current == nil)
}

@Test(
    "a dashboard open when the folder changes keeps writing to its own file, and its Undo goes",
    .spec("DSH-01", "DSH-06")
)
func dashboardUndoAcrossFolders() async throws {
    let root = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let first = root.appending(path: "first", directoryHint: .isDirectory)
    let second = root.appending(path: "second", directoryHint: .isDirectory)
    for folder in [first, second] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try DashboardFile.encode(Dashboard(title: "Ops", widgets: [notes]))
            .write(to: folder.appending(path: "Ops.dashboard.json"))
    }
    let library = DashboardLibrary(
        settingsURL: root.appending(path: "Dashboards.json"), defaultFolder: first, usesTrash: false)
    let workspace = WorkspaceModel(connections: [sample], connector: ScriptedDatabaseConnector())
    let dashboards = DashboardsModel(workspace: workspace, library: library)
    let undo = manualUndo()
    dashboards.undoManager = undo
    workspace.selection = .dashboard("Ops")
    await dashboards.openSelection()
    let model = try #require(dashboards.current)
    grouped(undo) { model.setTitle("Ops 1") }
    await model.flush()

    await dashboards.useFolder(second)
    #expect(!undo.canUndo && dashboards.current == nil)
    // Still alive (a view or an agent call holds it): its edits go to the file it was opened from.
    grouped(undo) { model.setTitle("Ops 2") }
    await model.flush()
    #expect(try DashboardFile.decode(Data(contentsOf: first.appending(path: "Ops.dashboard.json"))).title == "Ops 2")
    #expect(try DashboardFile.decode(Data(contentsOf: second.appending(path: "Ops.dashboard.json"))).title == "Ops")
}

// MARK: - Changes made outside Bison (DSH-01)

/// A dashboards folder in `root` with "Team" in it, opened.
@MainActor
private func openTeam(in root: URL, widgets: [DashboardWidget] = [notes]) async throws -> (
    DashboardsModel, DashboardModel, URL
) {
    let folder = root.appending(path: "Dashboards", directoryHint: .isDirectory)
    let library = DashboardLibrary(
        settingsURL: root.appending(path: "Dashboards.json"), defaultFolder: folder, usesTrash: false)
    await library.ready()
    let id = try await library.store.create(Dashboard(title: "Team", widgets: widgets))
    let workspace = WorkspaceModel(connections: [sample], connector: ScriptedDatabaseConnector())
    let dashboards = DashboardsModel(workspace: workspace, library: library)
    workspace.selection = .dashboard(id)
    await dashboards.openSelection()
    return (dashboards, try #require(dashboards.current), folder.appending(path: "\(id).dashboard.json"))
}

private let theirs = DashboardWidget(id: "t", title: "Theirs", kind: .text("t"), source: nil)

@Test("Reload shows changes made to the open dashboard's file outside Tallhorn", .spec("DSH-01"))
func dashboardReloadRereadsTheOpenOne() async throws {
    let root = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let (dashboards, model, file) = try await openTeam(in: root)
    let undo = manualUndo()
    dashboards.undoManager = undo
    grouped(undo) { model.setTitle("Ours") }
    await model.flush()

    // A git pull brings a teammate's widget.
    try DashboardFile.encode(Dashboard(title: "Ours", widgets: [notes, theirs])).write(to: file)
    await dashboards.reload()
    #expect(dashboards.current === model && model.dashboard.widgets.map(\.id) == ["n", "t"])
    // Undo would put back a version from before the pull: it's gone.
    #expect(!undo.canUndo)
    // An unchanged file is left as it is.
    await dashboards.reload()
    #expect(model.dashboard.widgets.map(\.id) == ["n", "t"])
}

@Test("an edit never overwrites changes made on disk since the dashboard was read", .spec("DSH-01", "DSH-06"))
func dashboardSaveRefusesOutsideChanges() async throws {
    let root = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let (_, model, file) = try await openTeam(in: root)

    // A pull, then an edit before any Reload: the edit isn't written, and Bison shows the file's version.
    try DashboardFile.encode(Dashboard(title: "Team", widgets: [notes, theirs])).write(to: file)
    model.remove("n")
    await model.flush()
    #expect(try DashboardFile.decode(Data(contentsOf: file)).widgets.map(\.id) == ["n", "t"])
    #expect(model.dashboard.widgets.map(\.id) == ["n", "t"])
    #expect(model.saveConflicts == 1 && model.problem?.title == "Couldn't save the dashboard")
    #expect(model.problem?.message.contains("changed outside Tallhorn") == true)

    // The next edit applies to that version, and saves.
    model.dismissProblem()
    model.remove("n")
    await model.flush()
    #expect(try DashboardFile.decode(Data(contentsOf: file)).widgets.map(\.id) == ["t"])
    #expect(model.problem == nil && model.saveConflicts == 1)

    // Edits queued behind a refused save don't reach the file either.
    try DashboardFile.encode(Dashboard(title: "Pulled", widgets: [theirs])).write(to: file)
    model.setTitle("One")
    model.setTitle("Two")
    await model.flush()
    #expect(try DashboardFile.decode(Data(contentsOf: file)).title == "Pulled")
    #expect(model.dashboard.title == "Pulled")
}

@Test("Try Again and Reload open a dashboard that couldn't be opened, and close one that's gone", .spec("DSH-01"))
func dashboardRetriesOpening() async throws {
    let root = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let (dashboards, _, file) = try await openTeam(in: root)
    let selection = dashboards.selectedID

    // Deleted outside Bison: Reload closes it and says why.
    try FileManager.default.removeItem(at: file)
    await dashboards.reload()
    #expect(dashboards.current == nil && dashboards.openProblem?.title == "Can't open this dashboard")

    // Back, but damaged: still a problem. Fixed: Try Again (Reload) opens it.
    try Data("{".utf8).write(to: file)
    await dashboards.reload()
    #expect(dashboards.current == nil && dashboards.openProblem != nil)
    try DashboardFile.encode(Dashboard(title: "Team", widgets: [theirs])).write(to: file)
    await dashboards.reload()
    #expect(dashboards.openProblem == nil && dashboards.current?.dashboard.widgets.map(\.id) == ["t"])
    #expect(dashboards.selectedID == selection)
}

@Test("the folder store saves only over the revision it read", .spec("DSH-01"))
func folderStoreRevisions() async throws {
    let folder = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = FolderDashboardStore(folder: folder, usesTrash: false)
    let id = try await store.create(Dashboard(title: "Ops"))
    let (_, revision) = try await store.read(id)
    let file = folder.appending(path: "\(id).dashboard.json")
    #expect(revision.bytes == (try Data(contentsOf: file)))

    try DashboardFile.encode(Dashboard(title: "Pulled")).write(to: file)
    await #expect(throws: DashboardFileChanged.self) {
        _ = try await store.save(Dashboard(title: "Mine"), id: id, replacing: revision)
    }
    #expect(try await store.load(id).title == "Pulled")
    let current = try await store.read(id).revision
    let saved = try await store.save(Dashboard(title: "Mine"), id: id, replacing: current)
    #expect(saved.bytes == (try Data(contentsOf: file)))
    // A file that's gone isn't the revision either.
    try FileManager.default.removeItem(at: file)
    await #expect(throws: DashboardFileChanged.self) {
        _ = try await store.save(Dashboard(title: "Mine"), id: id, replacing: saved)
    }
    await #expect(throws: (any Error).self) { _ = try await store.read(id) }
}

// MARK: - Runs that replace runs (DSH-04)

@Test("starting a run never leaves the replaced run's widgets loading", .spec("DSH-04"))
func dashboardRunReplacesRun() async throws {
    let connector = ScriptedDatabaseConnector()
    let table = DashboardWidget(id: "a", title: "A", kind: .table(TableSpec()), source: source("db.orders.find()"))
    let count = DashboardWidget(
        id: "b", title: "B", kind: .metric(MetricSpec()), source: source("db.orders.countDocuments({})"))
    let (model, _, _) = try await makeModel([table, count], connector: connector)

    // Back to back, as an agent's bind and save: the first run hasn't started when the second replaces it.
    model.run()
    model.run([count.id])
    await model.settled()
    for widget in [table, count] {
        guard case .loaded = model.state(of: widget) else {
            Issue.record("\(widget.id): \(model.state(of: widget))")
            continue
        }
    }

    // Refresh Widget while another widget is still loading: that one finishes too.
    connector.holdNextFind()
    model.run()
    try await waitWhile { !connector.isHoldingFind }
    #expect(model.state(of: table) == .loading)
    model.run([count.id])
    connector.releaseFind()
    await model.settled()
    guard case .loaded = model.state(of: table) else {
        Issue.record("expected the table to finish, got \(model.state(of: table))")
        return
    }
    #expect(!model.isRunning && model.lastRefreshed != nil)
}

// MARK: - Agents (DSH-07)

/// The agent driver over an "Ops" dashboard whose widgets read from `alias`.
@MainActor
private func agentDashboards(alias: String = "Sample") -> (
    WorkspaceAppController, DashboardsModel, InMemoryDashboards, WorkspaceModel
) {
    let store = InMemoryDashboards([
        "Ops": Dashboard(
            title: "Ops",
            widgets: [
                DashboardWidget(
                    id: "a", title: "Paid", kind: .metric(MetricSpec()),
                    source: source("db.orders.countDocuments({ status: 'paid' })", alias: alias)),
                DashboardWidget(
                    id: "b", title: "Orders", kind: .metric(MetricSpec()),
                    source: source("db.orders.countDocuments({})", alias: alias)),
            ])
    ])
    let workspace = WorkspaceModel(connections: [sample, production], connector: ScriptedDatabaseConnector())
    let dashboards = DashboardsModel(workspace: workspace, library: DashboardLibrary(store: store))
    let controller = WorkspaceAppController(driver: WorkspaceAppDriver(workspace: workspace, dashboards: dashboards))
    return (controller, dashboards, store, workspace)
}

@Test(
    "an agent's widget on a connection runs, and every widget the dashboard had runs to the end",
    .spec("DSH-07", "DSH-04"))
func agentWidgetRunsEveryWidget() async throws {
    let (controller, dashboards, _, _) = agentDashboards()
    let widget = DashboardWidget(
        id: "c", title: "Users", kind: .metric(MetricSpec()),
        source: DataSource(connection: "Sample", database: "qa_shop", query: "db.users.countDocuments({})"))
    _ = try await controller.saveDashboardWidget(
        widget, connectionID: sample.id.uuidString, to: checkedDashboard("Ops", in: controller), newTitle: nil,
        position: nil, activate: false)
    let model = try #require(dashboards.current)
    await model.settled()
    #expect(model.dashboard.widgets.map(\.id) == ["a", "b", "c"])
    for widget in model.dashboard.widgets {
        guard case .loaded = model.state(of: widget) else {
            Issue.record("\(widget.id): \(model.state(of: widget))")
            continue
        }
    }
}

@Test(
    "an agent's widget never makes a name mean its connection: that would move the user's widgets too",
    .spec("DSH-02", "DSH-07"))
func agentWidgetNeverBindsAName() async throws {
    // "shop-db" means no connection here: its widgets ask the user which one it is.
    let (controller, dashboards, store, _) = agentDashboards(alias: "shop-db")
    let ops = try await checkedDashboard("Ops", in: controller)
    let widget = DashboardWidget(
        id: "c", title: "Users", kind: .metric(MetricSpec()),
        source: DataSource(connection: "shop-db", database: "qa_shop", query: "db.users.countDocuments({})"))
    await #expect(throws: AppControlError.unavailable(DashboardRefusal.nameMeansAnotherConnection("shop-db"))) {
        _ = try await controller.saveDashboardWidget(
            widget, connectionID: sample.id.uuidString, to: ops, newTitle: nil, position: nil, activate: false)
    }
    // Refused before the dashboard was opened: nothing ran, moved or was bound.
    #expect(dashboards.current == nil && dashboards.library.bindings.connections.isEmpty)
    #expect(try await store.load("Ops").widgets.map(\.id) == ["a", "b"])
}

@Test(
    "the app doesn't let an agent change what a widget whose name means no connection reads; its title it may",
    .spec("DSH-02", "DSH-07"))
func agentKeepsWhatAWidgetThatRunsNowhereReads() async throws {
    // "shop-db" means no connection here.
    let (controller, _, store, _) = agentDashboards(alias: "shop-db")
    let ops = try await checkedDashboard("Ops", in: controller)
    var changed = try #require(ops.widgets.first?.widget)
    changed.source?.query = "db.orders.find()"
    await #expect(throws: AppControlError.unavailable(DashboardRefusal.runsNowhere)) {
        _ = try await controller.saveDashboardWidget(
            changed, connectionID: nil, to: ops, newTitle: nil, position: nil, activate: false)
    }
    var renamed = try #require(ops.widgets.first?.widget)
    renamed.title = "Paid orders"
    _ = try await controller.saveDashboardWidget(
        renamed, connectionID: nil, to: checkedDashboard("Ops", in: controller), newTitle: nil, position: nil,
        activate: false)
    let saved = try #require(try await store.load("Ops").widgets.first)
    #expect(saved.title == "Paid orders" && saved.source?.query == "db.orders.countDocuments({ status: 'paid' })")
}

@Test("an agent's dashboard edits can be undone in Tallhorn, on screen or not", .spec("DSH-07", "DSH-06"))
func agentEditsCanBeUndone() async throws {
    let (controller, dashboards, store, _) = agentDashboards()
    let undo = manualUndo()
    dashboards.undoManager = undo
    undo.beginUndoGrouping()
    #expect(
        try await controller.removeDashboardWidget("b", from: checkedDashboard("Ops", in: controller), activate: false)
            == false)
    undo.endUndoGrouping()
    #expect(undo.canUndo && undo.undoActionName == "Remove Widget")
    undo.undo()
    let model = try #require(dashboards.current)
    await model.flush()
    #expect(model.dashboard.widgets.map(\.id) == ["a", "b"])
    #expect(try await store.load("Ops").widgets.map(\.id) == ["a", "b"])
    // A dashboard opened before the window's undo manager was known gets it when it is.
    let (_, early, _, workspace) = agentDashboards()
    workspace.selection = .dashboard("Ops")
    await early.openSelection()
    #expect(early.current?.undoManager == nil)
    early.undoManager = undo
    #expect(early.current?.undoManager === undo)
}

@Test("an agent's edit applies to what's on disk now, never over a teammate's change", .spec("DSH-07", "DSH-01"))
func agentEditsFollowTheFile() async throws {
    let (controller, dashboards, store, _) = agentDashboards()
    #expect(try await controller.openDashboard(checkedDashboard("Ops", in: controller), activate: false) == false)
    // A pull adds a widget while the dashboard is open; the agent's call reads (and its policy checks) the pulled one.
    var pulled = try await store.load("Ops")
    pulled.widgets.append(notes)
    try await store.save(pulled, id: "Ops")
    #expect(
        try await controller.removeDashboardWidget("a", from: checkedDashboard("Ops", in: controller), activate: false)
            == false)
    #expect(try await store.load("Ops").widgets.map(\.id) == ["b", "n"])
    #expect(dashboards.current?.dashboard.widgets.map(\.id) == ["b", "n"])
}

/// A store whose file changes (a git pull) right before the next save.
private final class RacingDashboards: DashboardStore {
    let base: InMemoryDashboards
    private let pending: Mutex<Dashboard?>

    init(_ base: InMemoryDashboards, pullBeforeNextSave dashboard: Dashboard) {
        self.base = base
        pending = Mutex(dashboard)
    }

    func list() async throws -> [DashboardSummary] { try await base.list() }
    func read(_ id: String) async throws -> (dashboard: Dashboard, revision: DashboardRevision) {
        try await base.read(id)
    }
    func save(_ dashboard: Dashboard, id: String, replacing expected: DashboardRevision?) async throws
        -> DashboardRevision
    {
        let pulled = pending.withLock { value -> Dashboard? in
            let pulled = value
            value = nil
            return pulled
        }
        if let pulled { try await base.save(pulled, id: id) }
        return try await base.save(dashboard, id: id, replacing: expected)
    }
    func create(_ dashboard: Dashboard) async throws -> String { try await base.create(dashboard) }
    func delete(_ id: String) async throws { try await base.delete(id) }
}

@Test("an agent whose edit meets a change made outside Tallhorn is told to read the dashboard again", .spec("DSH-07"))
func agentEditMeetsOutsideChange() async throws {
    let base = InMemoryDashboards(["Ops": Dashboard(title: "Ops", widgets: [notes])])
    let store = RacingDashboards(base, pullBeforeNextSave: Dashboard(title: "Pulled", widgets: [notes, theirs]))
    let workspace = WorkspaceModel(connections: [sample], connector: ScriptedDatabaseConnector())
    let dashboards = DashboardsModel(workspace: workspace, library: DashboardLibrary(store: store))
    let controller = WorkspaceAppController(driver: WorkspaceAppDriver(workspace: workspace, dashboards: dashboards))
    let ops = try await checkedDashboard("Ops", in: controller)
    do {
        _ = try await controller.saveDashboard(ops, title: "Mine", refresh: nil, activate: false)
        Issue.record("the change was saved over the pull")
    } catch {
        guard case .failed(let message) = error else {
            Issue.record("unexpected \(error)")
            return
        }
        #expect(message.contains("changed outside Tallhorn") && message.contains("list_dashboards"))
    }
    #expect(try await base.load("Ops").title == "Pulled")
    #expect(dashboards.current?.dashboard.title == "Pulled" && dashboards.current?.saveConflicts == 1)
    // Trying again, with the dashboard read again, works.
    let saved = try await controller.saveDashboard(
        checkedDashboard("Ops", in: controller), title: "Mine", refresh: nil, activate: false)
    #expect(saved.dashboardID == "Ops")
    #expect(try await base.load("Ops").title == "Mine")
}

// MARK: - The builder across selection changes

@Test("a widget being edited comes back when its dashboard opens again after an agent switched away", .spec("DSH-06"))
func dashboardKeepsTheDraftAcrossSwitches() async throws {
    let store = InMemoryDashboards(["a": Dashboard(title: "A", widgets: [notes]), "b": Dashboard(title: "B")])
    let workspace = WorkspaceModel(connections: [sample], connector: ScriptedDatabaseConnector())
    let dashboards = DashboardsModel(workspace: workspace, library: DashboardLibrary(store: store))
    workspace.selection = .dashboard("a")
    await dashboards.openSelection()
    dashboards.current?.beginAddingWidget()
    dashboards.current?.builder?.draft.title = "Half done"

    workspace.selection = .dashboard("b")
    await dashboards.openSelection()
    #expect(dashboards.current?.builder == nil)
    workspace.selection = .dashboard("a")
    await dashboards.openSelection()
    #expect(dashboards.current?.builder?.draft.title == "Half done" && dashboards.current?.isEditing == true)

    // Only once, and not for a dashboard that was deleted or is in another folder.
    dashboards.current?.cancelDraft()
    workspace.selection = .dashboard("b")
    await dashboards.openSelection()
    workspace.selection = .dashboard("a")
    await dashboards.openSelection()
    #expect(dashboards.current?.builder == nil)
    dashboards.current?.beginEditing("n")
    workspace.selection = .dashboard("b")
    await dashboards.openSelection()
    await dashboards.delete("a")
    try await store.save(Dashboard(title: "A again"), id: "a")
    workspace.selection = .dashboard("a")
    await dashboards.openSelection()
    #expect(dashboards.current?.builder == nil)
}

@Test("saving an edited widget keeps its alias in the shared file", .spec("DSH-02"))
func dashboardCommitKeepsTheAlias() async throws {
    let widget = DashboardWidget(
        id: "w", title: "Orders", kind: .metric(MetricSpec()),
        source: source("db.orders.countDocuments({})", alias: "prod (read-only)"))
    let store = InMemoryDashboards()
    let (model, _, library) = try await makeModel([widget], store: store)
    try await library.bind("prod (read-only)", to: sample.id)
    model.beginEditing("w")
    model.builder?.draft.title = "All orders"
    #expect(await model.commitDraft())
    await model.flush()
    let saved = try await store.load("shop").widgets.first
    #expect(saved?.title == "All orders" && saved?.source?.connection == "prod (read-only)")
}

// MARK: - Files (DSH-01): off the main actor, read safely

/// Set by a job queued on the main actor; it runs before `work` returns only if `work` let the main actor go.
@MainActor
private final class MainActorProbe {
    var ran = false

    func isFree(during work: () async throws -> Void) async rethrows -> Bool {
        ran = false
        Task { self.ran = true }
        try await work()
        return ran
    }
}

@Test("dashboard files and settings are read and written off the main actor", .spec("DSH-01"))
func dashboardFilesLeaveTheMainActor() async throws {
    let root = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = FolderDashboardStore(folder: root.appending(path: "Dashboards"), usesTrash: false)
    let probe = MainActorProbe()
    #expect(try await probe.isFree { _ = try await store.create(Dashboard(title: "Ops")) })
    #expect(try await probe.isFree { _ = try await store.list() })
    #expect(try await probe.isFree { _ = try await store.read("Ops") })
    #expect(try await probe.isFree { _ = try await store.save(Dashboard(title: "Ops 2"), id: "Ops", replacing: nil) })
    #expect(try await probe.isFree { try await store.delete("Ops") })

    let library = DashboardLibrary(
        settingsURL: root.appending(path: "Dashboards.json"), defaultFolder: root.appending(path: "Dashboards"),
        usesTrash: false)
    #expect(await probe.isFree { await library.ready() })
    #expect(try await probe.isFree { try await library.bind("ops", to: UUID()) })
    #expect(try await probe.isFree { try await library.useFolder(root) })
}

@Test(
    "only regular files are read, and never more than the size limit: links to devices, pipes and huge files",
    .spec("DSH-01"))
func dashboardFilesAreReadSafely() async throws {
    let folder = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let manager = FileManager.default
    try manager.createSymbolicLink(
        at: folder.appending(path: "Zero.dashboard.json"), withDestinationURL: URL(fileURLWithPath: "/dev/zero"))
    #expect(mkfifo(folder.appending(path: "Pipe.dashboard.json").path, 0o600) == 0)
    let big = folder.appending(path: "big.bin")
    try Data(count: DashboardFile.maxBytes * 3).write(to: big)
    try manager.createSymbolicLink(at: folder.appending(path: "Big.dashboard.json"), withDestinationURL: big)
    let real = folder.appending(path: "real.json")
    try DashboardFile.encode(Dashboard(title: "Real")).write(to: real)
    try manager.createSymbolicLink(at: folder.appending(path: "Linked.dashboard.json"), withDestinationURL: real)
    let locked = folder.appending(path: "Locked.dashboard.json")
    try DashboardFile.encode(Dashboard(title: "Locked")).write(to: locked)
    try manager.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
    defer { try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: locked.path) }

    let list = try await FolderDashboardStore(folder: folder, usesTrash: false).list()
    let problems = Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0.problem) })
    #expect(problems["Zero"] == "This isn't a Tallhorn dashboard file.")
    #expect(problems["Pipe"] == "This isn't a Tallhorn dashboard file.")
    #expect(problems["Big"] == "The file is too large to be a dashboard.")
    #expect(problems["Locked"] == "Tallhorn couldn't read this file.")
    #expect(problems["Linked"] == .some(nil) && list.contains { $0.title == "Real" })
    #expect(try FolderDashboardStore.contents(of: big)?.count == DashboardFile.maxBytes + 1)
    #expect(try FolderDashboardStore.contents(of: folder.appending(path: "missing.json")) == nil)
    #expect(throws: POSIXError.self) { try FolderDashboardStore.contents(of: locked) }
}

@Test("a connection choice that can't be remembered says so, and the widgets still run", .spec("DSH-02"))
func dashboardBindingFailures() async throws {
    let root = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let blocker = root.appending(path: "blocker")
    try Data("x".utf8).write(to: blocker)
    // Settings that can't be written (their folder is a file).
    let library = DashboardLibrary(
        settingsURL: blocker.appending(path: "Dashboards.json"), defaultFolder: root.appending(path: "Dashboards"),
        usesTrash: false)
    await library.ready()
    let widget = DashboardWidget(
        id: "m", title: "Count", kind: .metric(MetricSpec()),
        source: source("db.orders.countDocuments({})", alias: "shop-db"))
    let id = try await library.store.create(Dashboard(title: "Shop", widgets: [widget]))
    let workspace = WorkspaceModel(connections: [sample], connector: ScriptedDatabaseConnector())
    let model = DashboardModel(
        id: id, dashboard: try await library.store.load(id), workspace: workspace, library: library,
        clock: TestClock())
    await model.bind("shop-db", to: sample.id)
    await model.settled()
    #expect(model.problem?.title == "Couldn't remember the connection")
    #expect(model.state(of: widget) == .loaded(.metric(MetricValue(text: 240.formatted(), unit: nil))))

    // The builder's pick, the same.
    model.dismissProblem()
    model.beginEditing("m")
    let builder = try #require(model.builder)
    builder.draft.connection = "elsewhere"
    await builder.chooseConnection(sample.id)
    #expect(await model.commitDraft())
    #expect(model.problem?.title == "Couldn't remember the connection")
}

/// Reads like the in-memory store; every save fails (a disk that's full, a folder that became read-only).
private final class UnwritableDashboards: DashboardStore {
    let base: InMemoryDashboards

    init(_ base: InMemoryDashboards) { self.base = base }

    func list() async throws -> [DashboardSummary] { try await base.list() }
    func read(_ id: String) async throws -> (dashboard: Dashboard, revision: DashboardRevision) {
        try await base.read(id)
    }
    func save(_ dashboard: Dashboard, id: String, replacing expected: DashboardRevision?) async throws
        -> DashboardRevision
    { throw CocoaError(.fileWriteOutOfSpace) }
    func create(_ dashboard: Dashboard) async throws -> String { try await base.create(dashboard) }
    func delete(_ id: String) async throws { try await base.delete(id) }
}

@Test("an agent whose change can't be saved is told why; a problem from before isn't blamed on it", .spec("DSH-07"))
func agentSaveFailures() async throws {
    let base = InMemoryDashboards(["Ops": Dashboard(title: "Ops", widgets: [notes])])
    let workspace = WorkspaceModel(connections: [sample], connector: ScriptedDatabaseConnector())
    let dashboards = DashboardsModel(workspace: workspace, library: DashboardLibrary(store: UnwritableDashboards(base)))
    let controller = WorkspaceAppController(driver: WorkspaceAppDriver(workspace: workspace, dashboards: dashboards))
    let ops = try await checkedDashboard("Ops", in: controller)
    await #expect(throws: AppControlError.self) {
        _ = try await controller.removeDashboardWidget("n", from: ops, activate: false)
    }
    #expect(dashboards.current?.problem == nil)  // reported to the agent, not left on screen
    // A change that doesn't save anything succeeds, even with an older problem on screen.
    let model = try #require(dashboards.current)
    model.setTitle("Mine")
    await model.flush()
    #expect(model.problem?.title == "Couldn't save the dashboard")
    let unchanged = try await controller.saveDashboard(
        checkedDashboard("Ops", in: controller), title: nil, refresh: nil, activate: false)
    #expect(unchanged.dashboardID == "Ops" && model.problem != nil)
}

// MARK: - Untrusted shared files (DSH-05)

@Test(
    "a shared dashboard with out-of-range values in its builds opens and runs without crashing",
    .spec("DSH-05", "DSH-08"))
func dashboardRunsOutOfRangeBuilds() async throws {
    func widget(_ id: String, _ build: String) -> String {
        #"""
        { "id": "\#(id)", "title": "\#(id)", "type": "table",
          "source": { "connection": "Sample", "database": "qa_shop", "collection": "orders", "query": "",
                      "build": \#(build) } }
        """#
    }
    let widgets = [
        widget("index", #"{ "dimension": { "field": "items", "array": "element", "index": 3000000000 } }"#),
        widget("size", #"{ "dimension": { "field": "total", "binning": "number", "size": 1e19 } }"#),
        widget(
            "days",
            #"{ "dimension": { "field": "status" }, "filters": [{ "field": "createdAt", "type": "last", "amount": 1e15, "unit": "day" }] }"#
        ),
        widget(
            "years",
            #"{ "dimension": { "field": "status" }, "filters": [{ "field": "createdAt", "type": "last", "amount": 1000000000, "unit": "year" }] }"#
        ),
    ]
    let json =
        #"{ "format": "tallhorn.dashboard", "version": 1, "title": "Shared", "widgets": ["#
        + widgets.joined(separator: ",") + "] }"
    let shared = try DashboardFile.decode(Data(json.utf8))
    let (model, _, _) = try await makeModel(shared.widgets)
    await model.runAndWait()
    for widget in model.dashboard.widgets {
        guard case .loaded = model.state(of: widget) else {
            Issue.record("\(widget.id): \(model.state(of: widget))")
            continue
        }
    }
}

// QA F-M12-4: refused widgets offered Try Again, which could never work; a cancelled one read "Not run yet".
@Test(
    "a widget that can't run as written asks to be edited; a cancelled one says so", .spec("DSH-05"),
    .timeLimit(.minutes(3)))
func refusedAndCancelledWidgets() async throws {
    let refused = DashboardWidget(
        id: "w", title: "Where", kind: .metric(MetricSpec()), source: source("db.orders.find({ $where: 'true' })"))
    let invalid = DashboardWidget(
        id: "i", title: "Bad", kind: .metric(MetricSpec()), source: source("db.orders.find({ a: "))
    let slow = DashboardWidget(
        id: "s", title: "Slow", kind: .metric(MetricSpec()), source: source("db.orders.countDocuments({})"))
    let connector = ScriptedDatabaseConnector()
    let (model, _, _) = try await makeModel([refused, invalid, slow], connector: connector)
    await model.runAndWait([refused.id, invalid.id])
    guard case .refused(let problem) = model.state(of: refused), case .refused = model.state(of: invalid) else {
        Issue.record("expected refusals: \(model.state(of: refused)), \(model.state(of: invalid))")
        return
    }
    #expect(problem.title == "Not allowed in dashboards")
    connector.holdNextCount()
    model.run([slow.id])
    try await waitWhile { !connector.isHoldingCount }
    model.cancel()
    #expect(model.state(of: slow) == .cancelled)
    connector.releaseCount()
    await model.settled()
    #expect(model.state(of: slow) == .cancelled)
}

// QA F-M12-5: a bin clamped to the largest size read "0 to 1".
@Test("number bins are labelled and drawn as ranges of their size", .spec("DSH-08"))
func numberBinRanges() {
    let data = ChartData(kind: .number, points: [.init(label: "0", number: 0, y: 3), .init(label: "x", y: 1)])
    let binned = data.binned(by: 1e15, locale: Locale(identifier: "en_US"))
    #expect(binned.binSize == 1e15)
    #expect(binned.points.map(\.label) == ["0 – 1,000,000,000,000,000", "x"])
    #expect(ChartData(kind: .text, points: []).binned(by: 5).binSize == nil)
    #expect(data.binned(by: .infinity).binSize == nil)
}

// QA F-M12-2: a renamed dashboard kept its old title in the sidebar until Reload, and the window said "Dashboards".
@MainActor
@Test("renaming the open dashboard renames its sidebar row and the window title at once", .spec("DSH-06", "UI-03"))
func renameShowsAtOnce() async throws {
    let store = InMemoryDashboards()
    try await store.save(Dashboard(title: "New Dashboard"), id: "d")
    let workspace = WorkspaceModel(connections: [sample], connector: ScriptedDatabaseConnector())
    let dashboards = DashboardsModel(workspace: workspace, library: DashboardLibrary(store: store))
    await dashboards.refreshList()
    workspace.selection = .dashboard("d")
    await dashboards.openSelection()
    #expect(dashboards.title(of: "d") == "New Dashboard")
    dashboards.current?.setTitle("QA Ops")
    #expect(dashboards.listedSummaries.map(\.title) == ["QA Ops"])
    #expect(dashboards.title(of: "d") == "QA Ops" && dashboards.title(of: "missing") == nil)
}
