import BSONCore
import BisonDomain
import BisonMCP
import BisonTestSupport
import Foundation
import MCPAudit
import MCPCore
import MCPPolicy
import MCPWire
import SuiteStorage
import SuiteTestSupport
import Testing

@testable import BisonFeatures

// The agent pipeline as the app builds it (`AgentsHost`): the policy, the dashboard tools, the app driver and the
// dashboards, over files that change while a call is in flight (DSH-02, DSH-07, MCP-02).

/// The user answering every approval panel with Allow.
private struct ApproveAll: ConfirmationPresenter {
    func present(_ request: ConfirmationRequest, principal: Principal) async -> ConfirmationAnswer { .allowOnce }
}

/// The policy, the tools and the app over `store`, with agents on, and a scripted database behind every connection.
private struct Pipeline {
    let connector = ScriptedDatabaseConnector()
    let workspace: WorkspaceModel
    let library: DashboardLibrary
    let dashboards: DashboardsModel
    let controller: WorkspaceAppController
    let server: MCPServer

    init(_ store: HookedDashboards, connections: [ConnectionProfile], approving: Bool = false) throws {
        workspace = WorkspaceModel(connections: connections, connector: connector)
        library = DashboardLibrary(store: store)
        dashboards = DashboardsModel(workspace: workspace, library: library)
        var preferences = AgentPreferences()
        preferences.isEnabled = true
        let enabled = preferences
        controller = WorkspaceAppController(driver: WorkspaceAppDriver(workspace: workspace, dashboards: dashboards))
        let presenter: any ConfirmationPresenter = approving ? ApproveAll() : DenyAllPresenter()
        server = try BisonMCPServerFactory.make(
            directory: WorkspaceDirectory(workspace: workspace, preferences: { enabled }), appController: controller,
            auditStore: AuditStore(database: try AppDatabase.inMemory(migrations: AuditStore.migrations)),
            presenter: presenter, clock: TestClock(), version: "test"
        ).server
    }

    /// A stateless `tools/call`; an error's text starts with its code, a result's with "ok:".
    func call(_ tool: String, _ arguments: [String: JSONValue]) async -> String {
        let meta: [String: JSONValue] = [
            MCPMeta.protocolVersionKey: "2026-07-28", MCPMeta.clientCapabilitiesKey: [:],
            MCPMeta.clientInfoKey: ["name": "Claude Code", "version": "2.1"],
        ]
        let params: JSONValue = ["name": .string(tool), "arguments": .object(arguments), "_meta": .object(meta)]
        let reply = await server.handle(
            .request(id: .int(1), method: "tools/call", params: params),
            connection: ConnectionContext(transport: "http", credentialID: "token"))
        guard case .response(_, let result)? = reply.message else { return "no result" }
        let text = result["content"]?.arrayValue?.first?["text"]?.stringValue ?? ""
        return result["isError"]?.boolValue == true ? text : "ok: \(text)"
    }

    /// Waits for the open dashboard's widgets to finish.
    func settled() async { await dashboards.current?.settled() }

    /// Whether anything ran on (or even connected to) `profile`.
    func touched(_ profile: ConnectionProfile) -> Bool { connector.calls.connectedURIs.contains(profile.uri) }
}

nonisolated private let shown = ConnectionProfile(name: "Sample", uri: "mongodb://sample", agentLevel: .showInApp)
private let hidden = ConnectionProfile(name: "Hidden", uri: "mongodb://hidden", agentLevel: .blocked)

private let notes = DashboardWidget(id: "notes", title: "Notes", kind: .text("Team notes"), source: nil)

private func counting(_ id: String, on alias: String, database: String = "qa_shop", query: String) -> DashboardWidget {
    DashboardWidget(
        id: id, title: id, kind: .metric(MetricSpec()),
        source: DataSource(connection: alias, database: database, collection: "orders", query: query))
}

private let paid = counting("paid", on: "Sample", query: "db.orders.countDocuments({ status: 'paid' })")
/// On the connection agents can't see.
private let payroll = counting("payroll", on: "Hidden", database: "hr", query: "db.pay.countDocuments({})")
/// "Ops" as a pull leaves it: with a widget on the connection agents can't see.
private let pulled = Dashboard(title: "Ops", widgets: [paid, payroll])

/// An agent's new widget on `connection`, added to "Ops" (or to a new dashboard, with `target`).
nonisolated private func newWidget(
    on connection: ConnectionProfile, _ target: [String: JSONValue] = ["dashboard": "Ops"]
) -> [String: JSONValue] {
    target.merging([
        "connection": .string(connection.id.uuidString), "database": "qa_shop", "collection": "orders",
        "query": "db.orders.countDocuments({})", "type": "metric", "title": "Orders", "activate": false,
    ]) { $1 }
}

private let changed = "app_unavailable: The dashboard changed since this call was checked"
private let nameMeansAnother = "agents don't change what a name means"

// MARK: - The dashboard that runs is the one the policy checked

@Test(
    "a dashboard file that changes between the policy check and the open runs nothing, old or new",
    .spec("DSH-07", "MCP-02"), .timeLimit(.minutes(3)))
func changedFileNeverRuns() async throws {
    let store = HookedDashboards(["Ops": Dashboard(title: "Ops", widgets: [paid])])
    let pipeline = try Pipeline(store, connections: [shown, hidden])
    // A pull lands as the tool reads the file: it adds a widget on a connection agents can't see.
    store.onRead { id, read in
        guard id == "Ops", read == 2 else { return }
        try? await store.base.save(pulled, id: "Ops")
    }
    let opened = await pipeline.call("open_dashboard", ["id": "Ops", "activate": false])
    await pipeline.settled()
    #expect(opened.hasPrefix(changed), "\(opened)")
    // Nothing ran, neither the pulled widget nor the version the policy checked, and the user's view didn't move.
    #expect(!pipeline.touched(hidden) && pipeline.connector.calls.counts.isEmpty)
    #expect(pipeline.dashboards.current == nil && pipeline.workspace.selection == nil)
    // Asked again, the policy sees the pulled widget, and refuses it.
    #expect(await pipeline.call("open_dashboard", ["id": "Ops", "activate": false]).hasPrefix("denied:"))
}

@Test(
    "the tools that change a dashboard don't run or change one whose file changed after the policy checked it",
    .spec("DSH-07", "MCP-02"), .timeLimit(.minutes(3)),
    arguments: [
        ("save_dashboard", ["id": "Ops", "title": "Mine", "activate": false]),
        ("save_dashboard_widget", newWidget(on: shown)),
        ("save_dashboard_widget", ["dashboard": "Ops", "widget": "paid", "title": "Mine", "activate": false]),
        ("remove_dashboard_widget", ["dashboard": "Ops", "widget": "paid", "activate": false]),
    ] as [(String, [String: JSONValue])])
func changedFileIsNeverChanged(tool: String, arguments: [String: JSONValue]) async throws {
    let store = HookedDashboards(["Ops": Dashboard(title: "Ops", widgets: [paid])])
    let pipeline = try Pipeline(store, connections: [shown, hidden])
    store.onRead { id, read in
        guard id == "Ops", read == 2 else { return }
        try? await store.base.save(pulled, id: "Ops")
    }
    let result = await pipeline.call(tool, arguments)
    await pipeline.settled()
    #expect(result.hasPrefix(changed), "\(result)")
    #expect(!pipeline.touched(hidden) && pipeline.connector.calls.counts.isEmpty)
    // The pull stays as it came: the agent's change wasn't applied to it.
    #expect(try await store.base.load("Ops") == pulled)
}

@Test(
    "a dashboard file whose names change only in Unicode form after the check is a changed dashboard",
    .spec("DSH-07", "MCP-02"), .timeLimit(.minutes(3)))
func renormalizedFileIsChanged() async throws {
    // "café" composed is on the list; decomposed it's another database to MongoDB, though Swift's == calls it equal.
    let composed = counting("cafe", on: "Sample", database: "caf\u{E9}", query: "db.orders.countDocuments({})")
    let decomposed = counting("cafe", on: "Sample", database: "cafe\u{301}", query: "db.orders.countDocuments({})")
    #expect(composed == decomposed)
    let listed = ConnectionProfile(
        name: "Sample", uri: "mongodb://sample", agentLevel: .showInApp, agentDatabases: ["caf\u{E9}"])
    let store = HookedDashboards(["Ops": Dashboard(title: "Ops", widgets: [composed])])
    let pipeline = try Pipeline(store, connections: [listed])
    store.onRead { id, read in
        guard read == 2 else { return }
        try? await store.base.save(Dashboard(title: "Ops", widgets: [decomposed]), id: id)
    }
    let opened = await pipeline.call("open_dashboard", ["id": "Ops", "activate": false])
    #expect(opened.hasPrefix(changed), "\(opened)")
    #expect(pipeline.connector.calls.counts.isEmpty && pipeline.dashboards.current == nil)
}

@Test(
    "an open dashboard whose file changes after the policy checked it keeps what it shows",
    .spec("DSH-07", "DSH-01"), .timeLimit(.minutes(3)))
func openDashboardKeepsTheCheckedVersion() async throws {
    let store = HookedDashboards(["Ops": Dashboard(title: "Ops", widgets: [paid])])
    let pipeline = try Pipeline(store, connections: [shown, hidden])
    // The user has it open (the first read).
    pipeline.workspace.selection = .dashboard("Ops")
    await pipeline.dashboards.openSelection()
    await pipeline.settled()
    // The policy reads it (the second read); the pull lands as the tool reads it (the third).
    store.onRead { id, read in
        guard id == "Ops", read == 3 else { return }
        try? await store.base.save(pulled, id: "Ops")
    }
    let opened = await pipeline.call("open_dashboard", ["id": "Ops", "activate": false])
    await pipeline.settled()
    #expect(opened.hasPrefix(changed), "\(opened)")
    #expect(!pipeline.touched(hidden))
    #expect(pipeline.dashboards.current?.dashboard.widgets.map(\.id) == ["paid"])
}

@Test(
    "reading dashboards for an agent never reloads or runs the open one, even when its file changed",
    .spec("DSH-07", "DSH-01"), .timeLimit(.minutes(3)))
func agentReadsRunNothing() async throws {
    let store = HookedDashboards(["Ops": Dashboard(title: "Ops", widgets: [paid])])
    let pipeline = try Pipeline(store, connections: [shown, hidden])
    pipeline.workspace.selection = .dashboard("Ops")
    await pipeline.dashboards.openSelection()
    await pipeline.settled()
    try await store.base.save(pulled, id: "Ops")
    // Listing, and a refused call's policy check, read the file: the pulled widget is refused, not run.
    #expect(await pipeline.call("list_dashboards", [:]).hasPrefix("ok:"))
    #expect(await pipeline.call("open_dashboard", ["id": "Ops", "activate": false]).hasPrefix("denied:"))
    await pipeline.settled()
    #expect(!pipeline.touched(hidden))
    #expect(pipeline.dashboards.current?.dashboard.widgets.map(\.id) == ["paid"])
}

@Test(
    "an agent's edit that meets a file changed after its check shows that version, and runs none of it",
    .spec("DSH-07", "DSH-01"), .timeLimit(.minutes(3)))
func agentEditConflictRunsNothing() async throws {
    let store = HookedDashboards(["Ops": Dashboard(title: "Ops", widgets: [paid])])
    let pipeline = try Pipeline(store, connections: [shown, hidden])
    // The pull lands after the tool opened (and checked) the dashboard, just before its edit is saved.
    store.onSave { id, _ in try? await store.base.save(pulled, id: id) }
    let result = await pipeline.call("save_dashboard", ["id": "Ops", "refresh": "1m", "activate": false])
    await pipeline.settled()
    #expect(result.hasPrefix("query_failed:") && result.contains("changed outside Tallhorn"), "\(result)")
    // Shown as DSH-01 says, waiting for the user's Refresh; its widget on the hidden connection never ran.
    let model = try #require(pipeline.dashboards.current)
    #expect(model.dashboard == pulled && model.state(of: payroll) == .idle && !model.isRunning)
    #expect(!pipeline.touched(hidden))
}

@Test(
    "a dashboard an agent creates opens as it was written: a file swapped in meanwhile never runs",
    .spec("DSH-07", "DSH-01"), .timeLimit(.minutes(3)),
    arguments: [
        ("save_dashboard", ["title": "Quarterly", "activate": false]),
        ("save_dashboard_widget", newWidget(on: shown, ["new_dashboard": "Quarterly"])),
    ] as [(String, [String: JSONValue])])
func createdDashboardRunsWhatWasWritten(tool: String, arguments: [String: JSONValue]) async throws {
    let store = HookedDashboards(["Ops": Dashboard(title: "Ops", widgets: [notes])])
    let pipeline = try Pipeline(store, connections: [shown, hidden])
    // As soon as the file appears, it's replaced with one that has a widget on the hidden connection.
    let swapped = Dashboard(title: "Quarterly", widgets: [payroll])
    store.onCreate { id, _ in try? await store.base.save(swapped, id: id) }
    _ = await pipeline.call(tool, arguments)
    await pipeline.settled()
    let model = try #require(pipeline.dashboards.current)
    #expect(model.id == "Quarterly" && model.state(of: payroll) == .idle)
    #expect(!pipeline.touched(hidden))
    // The swapped file was never written over: an agent's widget meets it as a change made outside Bison.
    #expect(try await store.base.load("Quarterly") == swapped)
}

@Test(
    "deleting a dashboard for an agent doesn't reload, open or run any other one", .spec("DSH-07", "DSH-01"),
    .timeLimit(.minutes(3)))
func agentDeleteRunsNothingElse() async throws {
    let store = HookedDashboards([
        "Ops": Dashboard(title: "Ops", widgets: [paid]), "Old": Dashboard(title: "Old", widgets: [notes]),
    ])
    let pipeline = try Pipeline(store, connections: [shown, hidden], approving: true)
    pipeline.workspace.selection = .dashboard("Ops")
    await pipeline.dashboards.openSelection()
    await pipeline.settled()
    try await store.base.save(pulled, id: "Ops")
    #expect(await pipeline.call("delete_dashboard", ["id": "Old"]).hasPrefix("ok:"))
    await pipeline.settled()
    #expect(!pipeline.touched(hidden))
    #expect(pipeline.dashboards.current?.dashboard.widgets.map(\.id) == ["paid"])
    #expect(pipeline.dashboards.summaries.map(\.id) == ["Ops"])
}

/// Dashboards run production widgets without asking (DSH-05), so the agent's own approval is what keeps a query it
/// writes from running there unseen.
@Test(
    "an agent's widget query on production asks first, though dashboards run production widgets without asking",
    .spec("MCP-37", "DSH-05"), .timeLimit(.minutes(3)))
func productionWidgetAsksDespiteRunOn() async throws {
    let prod = ConnectionProfile(
        name: "Prod", uri: "mongodb://prod", environment: .production, agentLevel: .read)
    let store = HookedDashboards(["Ops": Dashboard(title: "Ops", widgets: [notes])])
    let pipeline = try Pipeline(store, connections: [shown, prod])
    let result = await pipeline.call("save_dashboard_widget", newWidget(on: prod))
    #expect(result.hasPrefix("user_rejected:"), "\(result)")
    #expect(!pipeline.touched(prod) && pipeline.dashboards.current == nil)
    #expect(try await store.base.load("Ops").widgets.map(\.id) == ["notes"])
}

// MARK: - Agents never change what a connection's name means (DSH-02)

@Test(
    "a widget put on a connection is refused when other dashboards use its name for a connection agents can't see",
    .spec("DSH-02", "DSH-07"), .timeLimit(.minutes(3)))
func nameMeaningAHiddenConnection() async throws {
    // On this Mac the user chose the hidden connection for the team's "Sample" widgets.
    let store = HookedDashboards([
        "Ops": Dashboard(title: "Ops", widgets: [notes]),
        "Team": Dashboard(title: "Team", widgets: [counting("team", on: "Sample", query: "db.orders.find()")]),
    ])
    let pipeline = try Pipeline(store, connections: [shown, hidden])
    try await pipeline.library.bind("Sample", to: hidden.id)
    let result = await pipeline.call("save_dashboard_widget", newWidget(on: shown))
    await pipeline.settled()
    #expect(result.hasPrefix("denied:") && result.contains(nameMeansAnother), "\(result)")
    #expect(!result.contains("“Hidden”"), "\(result)")
    // The user's choice stands, so the team's widgets still mean what they meant, and nothing was added or run.
    #expect(pipeline.library.bindings.connections == ["Sample": hidden.id])
    #expect(try await store.base.load("Ops").widgets.map(\.id) == ["notes"])
    #expect(pipeline.connector.calls.counts.isEmpty && pipeline.dashboards.current == nil)
}

@Test(
    "a widget put on a connection is refused when other dashboards use its name for another, even one agents see",
    .spec("DSH-02", "DSH-07", "MCP-02"), .timeLimit(.minutes(3)))
func nameMeaningAnotherConnection() async throws {
    // "Sample" lists only qa_shop for agents; the team's "Sample" widget reads hr, on the connection the user chose.
    let listed = ConnectionProfile(
        name: "Sample", uri: "mongodb://listed", agentLevel: .showInApp, agentDatabases: ["qa_shop"])
    let other = ConnectionProfile(name: "Other", uri: "mongodb://other", agentLevel: .showInApp)
    let store = HookedDashboards([
        "Ops": Dashboard(title: "Ops", widgets: [notes]),
        "Team": Dashboard(
            title: "Team", widgets: [counting("team", on: "Sample", database: "hr", query: "db.pay.find()")]),
    ])
    let pipeline = try Pipeline(store, connections: [listed, other])
    try await pipeline.library.bind("Sample", to: other.id)
    let result = await pipeline.call("save_dashboard_widget", newWidget(on: listed))
    #expect(result.hasPrefix("denied:") && result.contains(nameMeansAnother), "\(result)")
    #expect(!result.contains("“hr”") && !result.contains("“Other”"), "\(result)")
    #expect(pipeline.library.bindings.connections == ["Sample": other.id])
    #expect(try await store.base.load("Ops").widgets.map(\.id) == ["notes"])
}

@Test(
    "a name no widget uses yet but that means no single connection here is refused before anything is created or run",
    .spec("DSH-02", "DSH-07"), .timeLimit(.minutes(3)),
    arguments: [["dashboard": "Ops"], ["new_dashboard": "Sales"]] as [[String: JSONValue]])
func ambiguousNameRefusedFirst(target: [String: JSONValue]) async throws {
    // Two connections are named "Sample"; agents can't see the second, and no widget uses the name.
    let twin = ConnectionProfile(name: "Sample", uri: "mongodb://twin", agentLevel: .blocked)
    let store = HookedDashboards(["Ops": Dashboard(title: "Ops", widgets: [notes])])
    let pipeline = try Pipeline(store, connections: [shown, twin])
    let result = await pipeline.call("save_dashboard_widget", newWidget(on: shown, target))
    #expect(result.hasPrefix("app_unavailable:") && result.contains(nameMeansAnother), "\(result)")
    // No file was created, nothing was opened, and the user's view didn't move.
    #expect(try await store.base.list().map(\.id) == ["Ops"])
    #expect(pipeline.dashboards.current == nil && pipeline.workspace.selection == nil)
    #expect(pipeline.connector.calls.counts.isEmpty)
}

@Test(
    "a connection choice the user makes while an agent's call is in flight is caught: the widget isn't saved or run",
    .spec("DSH-02", "DSH-07"), .timeLimit(.minutes(3)))
func nameChangedWhileTheCallRuns() async throws {
    // The team's "Sample" widget runs on "Sample" (the only connection with that name) when the policy checks.
    let store = HookedDashboards([
        "Ops": Dashboard(title: "Ops", widgets: [notes]),
        "Team": Dashboard(title: "Team", widgets: [counting("team", on: "Sample", query: "db.orders.find()")]),
    ])
    let pipeline = try Pipeline(store, connections: [shown, hidden])
    let library = pipeline.library
    // As the tool opens "Ops" (its second read), the user picks the hidden connection for "Sample".
    store.onRead { id, read in
        guard id == "Ops", read == 2 else { return }
        try? await library.bind("Sample", to: hidden.id)
    }
    let result = await pipeline.call("save_dashboard_widget", newWidget(on: shown))
    await pipeline.settled()
    #expect(result.hasPrefix("app_unavailable:") && result.contains(nameMeansAnother), "\(result)")
    #expect(library.bindings.connections == ["Sample": hidden.id])
    #expect(try await store.base.load("Ops").widgets.map(\.id) == ["notes"])
    #expect(pipeline.connector.calls.counts.isEmpty && !pipeline.touched(hidden))
}

@Test(
    "a widget on a connection whose name means it is saved and runs there, and no name is bound",
    .spec("DSH-02", "DSH-07"), .timeLimit(.minutes(3)))
func widgetRunsWhereItsNameMeans() async throws {
    let store = HookedDashboards([
        "Ops": Dashboard(title: "Ops", widgets: [notes]),
        "Team": Dashboard(title: "Team", widgets: [counting("team", on: "Sample", query: "db.orders.find()")]),
    ])
    let pipeline = try Pipeline(store, connections: [shown, hidden])
    let result = await pipeline.call("save_dashboard_widget", newWidget(on: shown))
    await pipeline.settled()
    #expect(result.hasPrefix("ok:"), "\(result)")
    #expect(try await store.base.load("Ops").widgets.map(\.title) == ["Notes", "Orders"])
    #expect(pipeline.connector.calls.counts == [[:]])
    #expect(pipeline.connector.calls.connectedURIs == [shown.uri])
    #expect(pipeline.library.bindings.connections.isEmpty)
}
