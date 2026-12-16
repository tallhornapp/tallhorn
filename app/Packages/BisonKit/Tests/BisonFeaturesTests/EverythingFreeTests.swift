import BisonDomain
import BisonTestSupport
import Foundation
import MCPAudit
import MCPTransports
import SuiteKeychain
import SuiteStorage
import SuiteTestSupport
import Testing

@testable import BisonFeatures

// Every feature works in every build, with nothing to buy or unlock (FREE-01).

/// A folder of the test's own, for a fresh install's data.
private func emptyFolder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appending(
        path: "bison-free-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
}

/// The app as a Release build starts it on an empty data folder: no test hook can unlock anything. It may reach the
/// real login keychain, so no test turns agents on through it.
@MainActor
private func freshInstall(in folder: URL) -> AppEnvironment {
    .live(
        configuration: .resolve(
            environment: [:], arguments: ["Tallhorn"], defaultDataDirectory: folder, honourTestHooks: false))
}

private let ops = Dashboard(
    title: "Ops",
    widgets: [
        DashboardWidget(
            id: "orders", title: "Orders", kind: .table(TableSpec()),
            source: DataSource(
                connection: "Sample", database: "qa_shop", collection: "orders", query: "db.orders.find({})"),
            width: 1)
    ])

// MARK: - Dashboards

@MainActor
@Test("a fresh install opens the dashboard in its folder", .spec("FREE-01", "DSH-01"), .timeLimit(.minutes(3)))
func freshInstallOpensADashboard() async throws {
    let folder = try emptyFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = FolderDashboardStore(
        folder: folder.appending(path: "Dashboards", directoryHint: .isDirectory), usesTrash: false)
    let id = try await store.create(Dashboard(title: "Ops"))

    let app = freshInstall(in: folder)
    app.workspace.selection = .dashboard(id)
    await app.dashboards.openSelection()
    #expect(app.dashboards.current?.dashboard.title == "Ops")
    #expect(app.dashboards.openProblem == nil)
}

@MainActor
@Test("an opened dashboard runs its widgets", .spec("FREE-01", "DSH-03"), .timeLimit(.minutes(3)))
func openedDashboardRunsItsWidgets() async throws {
    let folder = try emptyFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let library = DashboardLibrary(
        settingsURL: folder.appending(path: "Dashboards.json"),
        defaultFolder: folder.appending(path: "Dashboards", directoryHint: .isDirectory))
    let id = try await library.store.create(ops)
    let orders = MongoNamespace(database: "qa_shop", collection: "orders")
    let workspace = WorkspaceModel(
        connections: [ConnectionProfile(name: "Sample", uri: "mongodb://sample")],
        connector: ScriptedDatabaseConnector(documents: [orders: [["_id": 1, "total": 12], ["_id": 2, "total": 30]]]))
    let dashboards = DashboardsModel(workspace: workspace, library: library)

    workspace.selection = .dashboard(id)
    await dashboards.openSelection()
    let open = try #require(dashboards.current)
    await open.settled()
    let widget = try #require(open.dashboard.widgets.first)
    guard case .loaded(.rows(let rows, truncated: false)) = open.state(of: widget) else {
        Issue.record("not loaded: \(open.state(of: widget))")
        return
    }
    #expect(rows.map { $0["total"] } == [12, 30])
}

@MainActor
@Test(
    "New Dashboard on a fresh install makes one and edits it", .spec("FREE-01", "DSH-06"), .timeLimit(.minutes(3)))
func freshInstallMakesADashboard() async throws {
    let folder = try emptyFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let app = freshInstall(in: folder)
    let id = try #require(await app.dashboards.create())

    #expect(app.workspace.selection == .dashboard(id))
    let open = try #require(app.dashboards.current)
    #expect(open.dashboard.title == "New Dashboard" && open.isEditing)
    let files = try FileManager.default.contentsOfDirectory(atPath: folder.appending(path: "Dashboards").path)
    #expect(files == ["New Dashboard.dashboard.json"])
}

// MARK: - Agents

@MainActor
@Test(
    "a fresh install has agents off and listens on nothing", .spec("FREE-01", "MCP-01"), .timeLimit(.minutes(3)))
func freshInstallHasAgentsOff() async throws {
    // This install reads the test process's own preferences: with agents saved as on there, it would listen and use the
    // login keychain.
    try #require(!AgentPreferences.load(from: .standard).isEnabled)
    let folder = try emptyFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let app = freshInstall(in: folder)
    app.agents.launch()
    await app.agents.settled()
    #expect(!app.agents.preferences.isEnabled)
    #expect(app.agents.status == .off && app.agents.serverURL == nil)
}

/// A host on preferences and a Keychain of the test's own.
@MainActor
private func host(defaults: UserDefaults, keychain: any KeychainClient = InMemoryKeychainClient()) throws -> AgentsHost
{
    AgentsHost(
        workspace: WorkspaceModel(
            connections: [ConnectionProfile(name: "Local", uri: "mongodb://h")], connector: ScriptedDatabaseConnector()),
        auditStore: AuditStore(database: try AppDatabase.inMemory(migrations: AuditStore.migrations)),
        keychain: keychain, defaults: defaults, presenter: DenyAllPresenter())
}

private func ownDefaults() throws -> UserDefaults {
    let name = "bison.tests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: name))
    defaults.removePersistentDomain(forName: name)
    return defaults
}

/// The names `tools/list` returns over the socket, as a client asks for them.
private func toolNames(at url: URL, token: String) async throws -> [String] {
    var request = URLRequest(url: url)
    // A full parallel run can queue the call behind a minute of main-actor tests; the default 60 s timed out.
    request.timeoutInterval = 600
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    let meta: [String: Any] = [
        "io.modelcontextprotocol/protocolVersion": "2026-07-28", "io.modelcontextprotocol/clientCapabilities": [:],
        "io.modelcontextprotocol/clientInfo": ["name": "Test Agent", "version": "1"],
    ]
    request.httpBody = try JSONSerialization.data(withJSONObject: [
        "jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": ["_meta": meta],
    ])
    let (data, _) = try await URLSession.shared.data(for: request)
    let reply = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    let result = try #require(reply["result"] as? [String: Any], "\(String(decoding: data, as: UTF8.self))")
    return try #require(result["tools"] as? [[String: Any]]).compactMap { $0["name"] as? String }
}

@MainActor
@Test(
    "after consent an agent is offered all 34 tools; declined, nothing listens", .spec("FREE-01", "MCP-01"),
    .timeLimit(.minutes(3)))
func consentOffersEveryTool() async throws {
    let agents = try host(defaults: ownDefaults())
    agents.setEnabled(true)
    agents.cancelEnable()
    await agents.settled()
    #expect(!agents.preferences.isEnabled && agents.serverURL == nil)

    agents.setEnabled(true)
    #expect(agents.isAskingToEnable)
    await agents.confirmEnable()
    await agents.settled()
    let url = try #require(agents.serverURL)
    #expect(url.host() == "127.0.0.1")
    let names = try await toolNames(at: url, token: agents.token)
    #expect(Set(names).count == 34 && names.count == 34)
    // What needed Pro in 1.2.0.
    #expect(Set(names).isSuperset(of: ["list_dashboards", "save_dashboard_widget", "find", "run_saved_query"]))
    agents.setEnabled(false)
    await agents.settled()
    #expect(agents.serverURL == nil)
}

@MainActor
@Test(
    "a switch saved as on listens at launch with the same token", .spec("FREE-01", "MCP-13"), .timeLimit(.minutes(3)))
func savedSwitchListensAtLaunch() async throws {
    let defaults = try ownDefaults()
    let keychain = InMemoryKeychainClient()
    let token = BearerTokenAuthenticator.generateToken()
    try keychain.set(token, service: AgentsHost.keychainService, account: AgentsHost.keychainAccount)
    var saved = AgentPreferences()
    saved.isEnabled = true
    saved.save(to: defaults)

    let agents = try host(defaults: defaults, keychain: keychain)
    agents.launch()
    await agents.settled()
    #expect(agents.serverURL != nil && !agents.isAskingToEnable)
    #expect(agents.token == token)
    #expect(try keychain.get(service: AgentsHost.keychainService, account: AgentsHost.keychainAccount) == token)
    agents.setEnabled(false)
    await agents.settled()
}

@MainActor
@Test("a switch saved as off listens on nothing", .spec("FREE-01", "MCP-01"), .timeLimit(.minutes(3)))
func savedSwitchOffStaysOff() async throws {
    let defaults = try ownDefaults()
    var saved = AgentPreferences()
    saved.isEnabled = false
    saved.save(to: defaults)
    let agents = try host(defaults: defaults)
    agents.launch()
    await agents.settled()
    #expect(agents.status == .off && agents.serverURL == nil)
}
