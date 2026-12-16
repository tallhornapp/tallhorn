import BSONCore
import BisonDomain
import BisonMCP
import BisonTestSupport
import Foundation
import MCPAudit
import MCPPolicy
import MCPTransports
import SuiteCore
import SuiteKeychain
import SuiteStorage
import SuiteTestSupport
import Testing

@testable import BisonFeatures

private let orders = MongoNamespace(database: "qa_shop", collection: "orders")

private func makeWorkspace() -> (WorkspaceModel, UUID, ScriptedDatabaseConnector) {
    let profile = ConnectionProfile(name: "Local", uri: "mongodb://h", agentLevel: .read)
    let connector = ScriptedDatabaseConnector()
    return (WorkspaceModel(connections: [profile], connector: connector), profile.id, connector)
}

private func isolatedDefaults() -> UserDefaults {
    let name = "bison.tests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name) ?? .standard
    defaults.removePersistentDomain(forName: name)
    return defaults
}

// MARK: - App control (SPEC §6.4)

@Test("agents open connections and collections as tabs, and activation is asked for only when wanted", .spec("MCP-37"))
func driverNavigation() async throws {
    let (workspace, id, _) = makeWorkspace()
    var activations = 0
    let driver = WorkspaceAppDriver(workspace: workspace) {
        activations += 1
        return true
    }
    let controller = WorkspaceAppController(driver: driver)
    let opened = try await controller.openConnection(id.uuidString, activate: false)
    #expect(opened.connected && !opened.activated && activations == 0)
    #expect(workspace.selection == .connection(id))

    let tab = try await controller.openCollection(id.uuidString, namespace: orders, view: .indexes, activate: true)
    #expect(tab.activated && activations == 1)
    #expect(workspace.activeTab?.section == .indexes)
    // An indexes tab has no query selection (and doesn't grow a documents model by being asked).
    #expect(await controller.currentSelection()?.namespace == nil)
    #expect(workspace.activeTab?.id.uuidString == tab.tabID)

    let tabs = await controller.openTabs()
    #expect(tabs.count == 1 && tabs[0].isActive && tabs[0].kind == "indexes")
    // Every view opens its own section (a view that doesn't exist can't be asked for).
    for (view, section) in [(CollectionView.aggregation, CollectionSection.aggregation), (.documents, .documents)] {
        _ = try await controller.openCollection(id.uuidString, namespace: orders, view: view, activate: false)
        #expect(workspace.activeTab?.section == section)
    }
    await #expect(throws: AppControlError.self) {
        _ = try await controller.openConnection(UUID().uuidString, activate: false)
    }
    await #expect(throws: AppControlError.self) { try await controller.focusTab("nope") }
    await #expect(throws: AppControlError.self) {
        try await controller.closeTab(UUID().uuidString, discardingUnsavedChanges: false)
    }
    try await controller.focusTab(tab.tabID)
    try await controller.closeTab(tab.tabID, discardingUnsavedChanges: false)
    #expect(workspace.tabs.isEmpty)
}

@Test("show_query fills the query bar, runs it in Tallhorn and reports counts and a plan", .spec("MCP-37"))
func driverShowQuery() async throws {
    let (workspace, id, connector) = makeWorkspace()
    let controller = WorkspaceAppController(driver: WorkspaceAppDriver(workspace: workspace))
    let find = FindQuery(filter: ["status": "paid"], sort: ["_id": 1], limit: 2)
    let prefilled = try await controller.showQuery(
        id.uuidString, namespace: orders, query: .find(find), execute: false, activate: false)
    #expect(!prefilled.executed)
    let tab = try #require(workspace.activeTab)
    let documents = try #require(workspace.documents(for: tab))
    #expect(documents.draft.filter == #"{ status: "paid" }"#)
    #expect(documents.draft.limit == "2" && documents.draft.sort == "{ _id: 1 }")

    let ran = try await controller.showQuery(
        id.uuidString, namespace: orders, query: .find(find), execute: true, activate: false)
    #expect(ran.executed && ran.count != nil)
    #expect(!connector.calls.explains.isEmpty)

    let pipeline: [BSONDocument] = [["$match": ["status": "paid"]]]
    let aggregated = try await controller.showQuery(
        id.uuidString, namespace: orders, query: .pipeline(pipeline), execute: true, activate: false)
    #expect(aggregated.executed)
    #expect(workspace.activeTab?.section == .aggregation)
    let aggregation = try #require(workspace.activeTab.flatMap { workspace.aggregation(for: $0) })
    #expect(aggregation.draft.stages.count == 1)
}

@Test("show_document opens the matching document; explain and builder open in the right section")
func driverDocumentExplainAndBuilder() async throws {
    let (workspace, id, _) = makeWorkspace()
    let controller = WorkspaceAppController(driver: WorkspaceAppDriver(workspace: workspace))
    await workspace.connect(id)
    let sample = try #require(
        await (try? workspace.client(for: id)?.find(FindQuery(limit: 1), in: orders))?.documents.first)
    let found = try await controller.showDocument(
        id.uuidString, namespace: orders, id: try #require(sample["_id"]), activate: false)
    #expect(found.found)
    let documents = try #require(workspace.activeTab.flatMap { workspace.documents(for: $0) })
    #expect(documents.editor != nil)
    let missing = try await controller.showDocument(id.uuidString, namespace: orders, id: "nope", activate: false)
    #expect(!missing.found)

    let explain = try await controller.showExplain(
        id.uuidString, namespace: orders, query: .find(FindQuery(filter: ["status": "paid"])), activate: false)
    #expect(explain.summary != nil)
    #expect(documents.presentedExplain != nil)
    _ = try await controller.showExplain(
        id.uuidString, namespace: orders, query: .pipeline([["$match": ["a": 1]]]), activate: false)
    let builder = try await controller.openPipelineInBuilder(
        id.uuidString, namespace: orders, pipeline: [["$match": ["a": 1]], ["$limit": 5]], activate: false)
    #expect(builder.tabID == workspace.activeTab?.id.uuidString)
    #expect(workspace.activeTab.flatMap { workspace.aggregation(for: $0) }?.draft.stages.count == 2)
}

@Test("the current selection names the tab's namespace, query text and selected documents")
func driverSelection() async throws {
    let (workspace, id, _) = makeWorkspace()
    let controller = WorkspaceAppController(driver: WorkspaceAppDriver(workspace: workspace))
    #expect(await controller.currentSelection() == nil)
    workspace.selection = .connection(id)
    #expect(await controller.currentSelection()?.namespace == nil)
    _ = try await controller.showQuery(
        id.uuidString, namespace: orders, query: .find(FindQuery(filter: ["status": "paid"])), execute: true,
        activate: false)
    let documents = try #require(workspace.activeTab.flatMap { workspace.documents(for: $0) })
    documents.selection = [0]
    let selection = try #require(await controller.currentSelection())
    #expect(selection.namespace == orders && selection.queryText == #"{ status: "paid" }"#)
    #expect(selection.selectedIDs.count == 1 && selection.documents.count == 1)
}

@Test("the failing connection surfaces as an app-control failure")
func driverConnectFailure() async throws {
    let profile = ConnectionProfile(name: "Down", uri: "mongodb://h")
    let connector = ScriptedDatabaseConnector()
    connector.failConnect(with: Problem(title: "Can't reach h", message: "down"))
    let workspace = WorkspaceModel(connections: [profile], connector: connector)
    let controller = WorkspaceAppController(driver: WorkspaceAppDriver(workspace: workspace))
    let error = await #expect(throws: AppControlError.self) {
        _ = try await controller.openCollection(
            profile.id.uuidString, namespace: orders, view: .documents, activate: false)
    }
    #expect(error == .failed("Can't reach h"))
}

@Test("one agent request uses the Query Builder at a time; the run is what the agent sent", .spec("QRY-09", "QRY-10"))
func driverSerializesAgentRuns() async throws {
    let (workspace, id, _) = makeWorkspace()
    let builder = QueryBuilderModel(workspace: workspace, store: InMemorySavedQueries())
    var release: CheckedContinuation<Void, Never>?
    let controller = WorkspaceAppController(
        driver: WorkspaceAppDriver(workspace: workspace, queryBuilder: builder) {
            // Activation suspends: meanwhile the user edits the editor and another agent calls in.
            await withCheckedContinuation { release = $0 }
            return true
        })
    let first = Task {
        try await controller.openQueryBuilder(
            id.uuidString, database: "qa_shop", collection: nil, text: "db.orders.countDocuments({})",
            savedQueryID: nil, run: true, activate: true)
    }
    try await waitWhile { release == nil }
    builder.text = "db.orders.deleteMany({})"
    let second = await #expect(throws: AppControlError.self) {
        _ = try await controller.openQueryBuilder(
            id.uuidString, database: "qa_shop", collection: nil, text: "db.orders.find()", savedQueryID: nil,
            run: true, activate: false)
    }
    guard case .unavailable? = second else {
        Issue.record("expected busy, got \(String(describing: second))")
        return
    }
    release?.resume()
    let outcome = try await first.value
    #expect(outcome.executed && outcome.count == 240)
    #expect(builder.result.value == .count(240))
    #expect(builder.text == "db.orders.deleteMany({})")
}

@Test("agents open text or a saved query in the Query Builder and can run it for the user", .spec("QRY-09", "MCP-37"))
func driverOpenQueryBuilder() async throws {
    let (workspace, id, _) = makeWorkspace()
    let store = InMemorySavedQueries()
    let saved = SavedQuery(name: "Paid", scope: .global, text: #"{ status: "paid" }"#)
    try await store.save(saved)
    let builder = QueryBuilderModel(workspace: workspace, store: store)
    var activations = 0
    let controller = WorkspaceAppController(
        driver: WorkspaceAppDriver(workspace: workspace, queryBuilder: builder) {
            activations += 1
            return true
        })

    let shown = try await controller.openQueryBuilder(
        id.uuidString, database: "qa_shop", collection: "orders", text: "db.orders.find()", savedQueryID: nil,
        run: false, activate: true)
    #expect(!shown.executed && shown.activated && activations == 1)
    #expect(workspace.selection == .queryBuilder)
    #expect(builder.target == QueryBuilderModel.Target(connectionID: id, database: "qa_shop", collection: "orders"))
    #expect(builder.text == "db.orders.find()")
    #expect(builder.current == nil)

    let counted = try await controller.openQueryBuilder(
        id.uuidString, database: "qa_shop", collection: nil, text: "db.orders.countDocuments({})",
        savedQueryID: nil, run: true, activate: false)
    #expect(counted.executed && counted.count != nil && counted.duration != nil && activations == 1)

    let opened = try await controller.openQueryBuilder(
        id.uuidString, database: "qa_shop", collection: "orders", text: saved.text, savedQueryID: saved.id,
        run: true, activate: false)
    #expect(opened.executed)
    #expect(builder.current?.id == saved.id)
    guard case .loaded(let result) = builder.result else {
        Issue.record("expected results")
        return
    }
    #expect(opened.count == Int64(result.itemCount))

    let invalid = await #expect(throws: AppControlError.self) {
        _ = try await controller.openQueryBuilder(
            id.uuidString, database: "qa_shop", collection: "orders", text: "db.orders.find(", savedQueryID: nil,
            run: true, activate: false)
    }
    guard case .failed? = invalid else {
        Issue.record("expected a failure, got \(String(describing: invalid))")
        return
    }
    await #expect(throws: AppControlError.self) {
        _ = try await controller.openQueryBuilder(
            UUID().uuidString, database: "qa_shop", collection: nil, text: "{}", savedQueryID: nil, run: false,
            activate: false)
    }
    // Agents never run scripts, even ones typed into the editor.
    let script = await #expect(throws: AppControlError.self) {
        _ = try await controller.openQueryBuilder(
            id.uuidString, database: "qa_shop", collection: nil, text: "print(1); db.orders.find()",
            savedQueryID: nil, run: true, activate: false)
    }
    #expect(script == .failed("Agents can run single queries only; scripts need you to run them."))
    #expect(!builder.console.contains { $0.kind == .output })
    // A pipeline that writes isn't run for an agent.
    let write = await #expect(throws: AppControlError.self) {
        _ = try await controller.openQueryBuilder(
            id.uuidString, database: "qa_shop", collection: nil, text: "db.orders.aggregate([{ $out: 'x' }])",
            savedQueryID: nil, run: true, activate: false)
    }
    #expect(write == .failed("Agents can't run pipelines that write ($out or $merge)."))
    #expect(builder.scriptGate == nil)
    // Without a Query Builder (older hosts) the call says so instead of doing something else.
    let bare = WorkspaceAppController(driver: WorkspaceAppDriver(workspace: workspace))
    let unavailable = await #expect(throws: AppControlError.self) {
        _ = try await bare.openQueryBuilder(
            id.uuidString, database: "qa_shop", collection: nil, text: "{}", savedQueryID: nil, run: false,
            activate: false)
    }
    guard case .unavailable? = unavailable else {
        Issue.record("expected unavailable")
        return
    }
}

// MARK: - Directory

@Test("the directory lists connections with the global redaction patterns and connects on demand")
func directory() async throws {
    let (workspace, id, _) = makeWorkspace()
    var preferences = AgentPreferences()
    preferences.redactionPatterns = ["ssn"]
    preferences.isEnabled = true
    let directory = WorkspaceDirectory(workspace: workspace) { preferences }
    let connections = await directory.connections()
    #expect(connections.map(\.id) == [id.uuidString] && connections[0].redactedFieldPatterns == ["ssn"])
    #expect(!connections[0].isConnected)
    _ = try await directory.client(for: id.uuidString)
    #expect(workspace.node(id)?.state == .connected)
    _ = try await directory.client(for: id.uuidString)
    await #expect(throws: Problem.self) { _ = try await directory.client(for: "not-a-uuid") }
    #expect(await directory.settings().agentsEnabled)
}

@Test("a connection that fails to connect reports its problem to agents")
func directoryConnectFailure() async throws {
    let profile = ConnectionProfile(name: "Down", uri: "mongodb://h")
    let connector = ScriptedDatabaseConnector()
    connector.failConnect(with: Problem(title: "Can't reach h", message: "down"))
    let workspace = WorkspaceModel(connections: [profile], connector: connector)
    let directory = WorkspaceDirectory(workspace: workspace) { AgentPreferences() }
    let error = await #expect(throws: Problem.self) { _ = try await directory.client(for: profile.id.uuidString) }
    #expect(error?.title == "Can't reach h")
}

// MARK: - Agents host (MCP-01, MCP-13)

/// Clients are set up with Bison's address and its Keychain token: the token survived a relaunch but the automatic
/// port didn't (53725, then 59987, then 51289 in one day), so every registered client failed with "connection refused".
@MainActor
@Test("automatic mode keeps its port across relaunches", .spec("MCP-13"), .timeLimit(.minutes(3)))
func automaticPortIsKept() async throws {
    let keychain = InMemoryKeychainClient()
    let defaults = isolatedDefaults()
    func launch() throws -> AgentsHost {
        AgentsHost(
            workspace: makeWorkspace().0,
            auditStore: AuditStore(database: try AppDatabase.inMemory(migrations: AuditStore.migrations)),
            keychain: keychain, defaults: defaults, presenter: DenyAllPresenter())
    }
    let first = try launch()
    first.preferences.isEnabled = true
    await first.apply()
    guard case .running(let port) = first.status else {
        Issue.record("not running: \(first.status)")
        return
    }
    #expect(AgentPreferences.load(from: defaults).automaticPort == port)
    first.preferences.isEnabled = false  // quits: the port is free again
    await first.apply()

    let relaunched = try launch()
    relaunched.preferences.isEnabled = true
    await relaunched.apply()
    #expect(relaunched.status == .running(port: port))
    #expect(relaunched.portMove == nil)
    relaunched.preferences.isEnabled = false
    await relaunched.apply()
}

/// Another program listening where clients send their requests may have collected the token: the move comes with a
/// new one (before the new port accepts anything), and the notice stays until the user dismisses it.
@MainActor
@Test(
    "an automatic port another app holds moves to a free one with a new token, remembered, until dismissed",
    .spec("MCP-13"), .timeLimit(.minutes(3)), arguments: [false, true])
func takenAutomaticPortMoves(squatsIPv6Only: Bool) async throws {
    let defaults = isolatedDefaults()
    let keychain = InMemoryKeychainClient()
    let oldToken = BearerTokenAuthenticator.generateToken()
    try keychain.set(oldToken, service: AgentsHost.keychainService, account: AgentsHost.keychainAccount)
    let taken = UInt16(LocalSockets.unusedPort())
    let squatter = squatsIPv6Only ? LocalSockets.ipv6Listener(port: taken) : LocalSockets.listener(port: Int(taken)).fd
    try #require(squatter >= 0)
    defer { close(squatter) }
    var preferences = AgentPreferences()
    preferences.automaticPort = taken
    preferences.save(to: defaults)
    let host = AgentsHost(
        workspace: makeWorkspace().0,
        auditStore: AuditStore(database: try AppDatabase.inMemory(migrations: AuditStore.migrations)),
        keychain: keychain, defaults: defaults, presenter: DenyAllPresenter())
    host.preferences.isEnabled = true
    await host.apply()
    guard case .running(let port) = host.status else {
        Issue.record("not running: \(host.status)")
        return
    }
    #expect(port != taken)
    #expect(host.portMove == AgentPreferences.PortMove(from: taken, to: port))
    #expect(host.token != oldToken && !host.token.isEmpty)
    #expect(try keychain.get(service: AgentsHost.keychainService, account: AgentsHost.keychainAccount) == host.token)
    #expect(AgentPreferences.load(from: defaults).automaticPort == port)
    host.preferences.isEnabled = false
    await host.apply()
    #expect(AgentPreferences.load(from: defaults).portMove == host.portMove)  // kept until dismissed
    host.dismissPortMove()
    #expect(host.portMove == nil && AgentPreferences.load(from: defaults).portMove == nil)
}

@MainActor
@Test("a port the user chose is used as is and never remembered as automatic", .spec("MCP-13"), .timeLimit(.minutes(3)))
func chosenPortStaysTheUsers() async throws {
    let defaults = isolatedDefaults()
    let chosen = UInt16(LocalSockets.unusedPort())
    var automatic = UInt16(LocalSockets.unusedPort())
    while automatic == chosen { automatic = UInt16(LocalSockets.unusedPort()) }
    var preferences = AgentPreferences()
    preferences.automaticPort = automatic
    preferences.save(to: defaults)
    let host = AgentsHost(
        workspace: makeWorkspace().0,
        auditStore: AuditStore(database: try AppDatabase.inMemory(migrations: AuditStore.migrations)),
        keychain: InMemoryKeychainClient(), defaults: defaults, presenter: DenyAllPresenter())
    host.preferences.port = chosen
    host.preferences.isEnabled = true
    await host.apply()
    #expect(host.status == .running(port: chosen))
    #expect(host.preferences.automaticPort == automatic)
    // Back to automatic: agents move to the automatic port, which stays what it was.
    host.preferences.port = 0
    await host.apply()
    #expect(host.status == .running(port: automatic))
    #expect(host.preferences.automaticPort == automatic && host.portMove == nil)
    host.preferences.isEnabled = false
    await host.apply()
}

@Test(
    "agent access is off by default; turning it on serves MCP on loopback with a Keychain token",
    .spec("MCP-01", "MCP-13"))
func agentsHostLifecycle() async throws {
    let (workspace, _, _) = makeWorkspace()
    let keychain = InMemoryKeychainClient()
    let defaults = isolatedDefaults()
    let store = AuditStore(database: try AppDatabase.inMemory(migrations: AuditStore.migrations))
    let host = AgentsHost(
        workspace: workspace, auditStore: store, keychain: keychain, defaults: defaults, presenter: DenyAllPresenter())
    #expect(host.status == .off && host.serverURL == nil && host.token.isEmpty)
    await host.apply()
    #expect(host.status == .off)

    host.preferences.isEnabled = true
    await host.apply()
    guard case .running(let port) = host.status else {
        Issue.record("not running: \(host.status)")
        return
    }
    #expect(port > 0)
    #expect(host.serverURL?.absoluteString == "http://127.0.0.1:\(port)/mcp")
    #expect(host.token.count >= 40)
    #expect(try keychain.get(service: AgentsHost.keychainService, account: AgentsHost.keychainAccount) == host.token)
    #expect(AgentPreferences.load(from: defaults).isEnabled)

    // Unauthenticated requests are refused.
    var request = URLRequest(url: try #require(host.serverURL))
    // A full parallel run can queue the call behind a minute of main-actor tests; the default 60 s timed out.
    request.timeoutInterval = 600
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8)
    let (_, response) = try await URLSession.shared.data(for: request)
    #expect((response as? HTTPURLResponse)?.statusCode == 401)

    await host.apply()  // already running on an automatic port: nothing changes
    #expect(host.status == .running(port: port))

    let old = host.token
    host.regenerateToken()
    #expect(host.token != old)
    #expect(try keychain.get(service: AgentsHost.keychainService, account: AgentsHost.keychainAccount) == host.token)

    host.preferences.isEnabled = false
    await host.apply()
    #expect(host.status == .off && host.serverURL == nil)
}

@Test("the agent indicator is off until the server runs, and warns when a connection allows writes", .spec("MCP-42"))
func agentIndicator() async throws {
    let readOnly = ConnectionProfile(name: "Locked", uri: "mongodb://h", isReadOnly: true, agentLevel: .readWrite)
    let reader = ConnectionProfile(name: "Reader", uri: "mongodb://h", agentLevel: .read)
    let workspace = WorkspaceModel(connections: [readOnly, reader], connector: ScriptedDatabaseConnector())
    let store = AuditStore(database: try AppDatabase.inMemory(migrations: AuditStore.migrations))
    let host = AgentsHost(
        workspace: workspace, auditStore: store, keychain: InMemoryKeychainClient(), defaults: isolatedDefaults(),
        presenter: DenyAllPresenter())
    #expect(host.indicator == .off)

    host.preferences.isEnabled = true
    await host.apply()
    // A read-only connection never takes writes, whatever its agent level says.
    #expect(host.indicator == .readOnly)

    let writer = ConnectionProfile(name: "Writer", uri: "mongodb://h", agentLevel: .readWrite)
    let writable = WorkspaceModel(connections: [writer], connector: ScriptedDatabaseConnector())
    let writableHost = AgentsHost(
        workspace: writable, auditStore: store, keychain: InMemoryKeychainClient(), defaults: isolatedDefaults(),
        presenter: DenyAllPresenter())
    writableHost.preferences.isEnabled = true
    await writableHost.apply()
    #expect(writableHost.indicator == .readWrite)

    host.preferences.isEnabled = false
    writableHost.preferences.isEnabled = false
    await host.apply()
    await writableHost.apply()
    #expect(host.indicator == .off && writableHost.indicator == .off)
}

@Test("agent access fails visibly without an audit log or when the port is taken")
func agentsHostFailures() async throws {
    let (workspace, _, _) = makeWorkspace()
    let defaults = isolatedDefaults()
    var preferences = AgentPreferences()
    preferences.isEnabled = true
    preferences.save(to: defaults)
    let noAudit = AgentsHost(
        workspace: workspace, auditStore: nil, keychain: InMemoryKeychainClient(), defaults: defaults,
        presenter: DenyAllPresenter())
    await noAudit.apply()
    guard case .failed(let problem) = noAudit.status else {
        Issue.record("expected failure")
        return
    }
    #expect(problem.title == "Agent access needs saved settings")

    let store = AuditStore(database: try AppDatabase.inMemory(migrations: AuditStore.migrations))
    let first = AgentsHost(
        workspace: workspace, auditStore: store, keychain: InMemoryKeychainClient(), defaults: isolatedDefaults(),
        presenter: DenyAllPresenter())
    first.preferences.isEnabled = true
    await first.apply()
    guard case .running(let port) = first.status else {
        Issue.record("first host not running")
        return
    }
    let second = AgentsHost(
        workspace: workspace, auditStore: store, keychain: InMemoryKeychainClient(), defaults: isolatedDefaults(),
        presenter: DenyAllPresenter())
    second.preferences.port = port
    second.preferences.isEnabled = true
    await second.apply()
    guard case .failed(let taken) = second.status else {
        Issue.record("expected the port to be taken")
        return
    }
    #expect(taken.recoverySuggestion != nil)
    first.preferences.isEnabled = false
    await first.apply()
}

@Test("preferences round-trip through defaults and fall back to safe defaults")
func agentPreferences() {
    let defaults = isolatedDefaults()
    #expect(AgentPreferences.load(from: defaults) == AgentPreferences())
    #expect(!AgentPreferences().isEnabled && AgentPreferences().confirmation == .always)
    var preferences = AgentPreferences()
    preferences.maxDocumentsPerCall = 120
    preferences.redactionPatterns = ["pin"]
    preferences.save(to: defaults)
    #expect(AgentPreferences.load(from: defaults) == preferences)
    let settings = preferences.agentSettings
    #expect(settings.caps.defaultDocuments == 120 && settings.redactionPatterns == ["pin"])
    defaults.set(Data("junk".utf8), forKey: AgentPreferences.defaultsKey)
    #expect(AgentPreferences.load(from: defaults) == AgentPreferences())
    #expect(AgentPreferences.parsePatterns("  pin \n\n*secret*\npin\n") == ["pin", "*secret*"])
    preferences.redactionPatterns = ["a", "b"]
    #expect(preferences.patternsText == "a\nb")
}

@Test("overlapping on → port → off changes end in the state the preferences ask for", .spec("MCP-01"))
func agentsHostSerializesChanges() async throws {
    let (workspace, _, _) = makeWorkspace()
    let store = AuditStore(database: try AppDatabase.inMemory(migrations: AuditStore.migrations))
    let host = AgentsHost(
        workspace: workspace, auditStore: store, keychain: InMemoryKeychainClient(), defaults: isolatedDefaults(),
        presenter: DenyAllPresenter())
    host.preferences.isEnabled = true
    host.preferences.port = 0
    host.preferences.isEnabled = false
    host.preferences.isEnabled = true
    await host.apply()
    guard case .running(let port) = host.status else {
        Issue.record("not running: \(host.status)")
        return
    }
    // Stop and immediately restart on the same port: the old listener must be gone first.
    host.preferences.port = port
    host.preferences.isEnabled = false
    await host.apply()
    #expect(host.status == .off)
    host.preferences.isEnabled = true
    await host.apply()
    #expect(host.status == .running(port: port))
    host.preferences.isEnabled = false
    await host.apply()
    #expect(host.status == .off)
}

@Test("a Keychain failure keeps agent access off and never replaces the stored token", .spec("MCP-13"))
func agentsHostKeychainFailures() async throws {
    let (workspace, _, _) = makeWorkspace()
    let store = AuditStore(database: try AppDatabase.inMemory(migrations: AuditStore.migrations))
    let failing = AgentsHost(
        workspace: workspace, auditStore: store, keychain: FailingKeychainClient(), defaults: isolatedDefaults(),
        presenter: DenyAllPresenter())
    failing.preferences.isEnabled = true
    await failing.apply()
    guard case .failed(let problem) = failing.status else {
        Issue.record("expected a failure")
        return
    }
    #expect(problem.title == "Tallhorn couldn't use its agent access token" && failing.token.isEmpty)
    failing.regenerateToken()
    #expect(failing.tokenProblem != nil && failing.token.isEmpty)

    let keychain = InMemoryKeychainClient()
    try keychain.set("existing-token", service: AgentsHost.keychainService, account: AgentsHost.keychainAccount)
    let host = AgentsHost(
        workspace: workspace, auditStore: store, keychain: keychain, defaults: isolatedDefaults(),
        presenter: DenyAllPresenter())
    #expect(host.token.isEmpty)  // not read at launch
    host.preferences.isEnabled = true
    await host.apply()
    #expect(host.token == "existing-token")
    host.preferences.isEnabled = false
    await host.apply()
}

@Test("parallel agent calls share one connection attempt", .spec("MCP-37"))
func directoryJoinsConnect() async throws {
    let (workspace, id, connector) = makeWorkspace()
    let directory = WorkspaceDirectory(workspace: workspace) { AgentPreferences() }
    connector.holdNextConnect()
    async let first = directory.client(for: id.uuidString)
    async let second = directory.client(for: id.uuidString)
    try await waitWhile { !connector.isHoldingConnect }
    connector.releaseConnect()
    _ = try await (first, second)
    #expect(connector.calls.connect == 1)
}

// MARK: - Agent Activity (MCP-41)

@Test("the activity log filters by client and decision, exports CSV and purges old rows", .spec("MCP-41"))
func auditLog() async throws {
    let store = AuditStore(database: try AppDatabase.inMemory(migrations: AuditStore.migrations))
    for (client, decision) in [("Claude Code", AuditDecision.allowed), ("Cursor", .deniedByPolicy)] {
        _ = try await store.append(
            AuditRecord(
                timestamp: Date(), clientName: client, transport: "http", method: "tools/call", tool: "find",
                decision: decision))
    }
    let model = AuditLogModel(store: store)
    await model.reload()
    #expect(model.records.value?.count == 2)
    model.clientFilter = "Cursor"
    await model.reload()
    #expect(model.records.value?.map(\.clientName) == ["Cursor"])
    model.clientFilter = ""
    model.decisionFilter = [.allowed]
    await model.reload()
    #expect(model.records.value?.map(\.clientName) == ["Claude Code"])
    let csv = try await model.csv()
    #expect(csv.contains("Claude Code") && !csv.contains("Cursor"))
    model.decisionFilter = []
    await model.purgeOld()
    #expect(model.records.value?.count == 2)  // nothing is older than 90 days
    #expect(model.query.limit == AuditLogModel.pageLimit)
}

// MARK: - Connect a client (MCP-14)

@Test("client setup masks the token on screen, copies the real one and merges config files", .spec("MCP-14"))
func clientSetup() throws {
    let off = ClientSetupModel(serverURL: nil, token: "t")
    #expect(off.problem != nil && off.guide == nil && !off.canUpdateConfigFile)
    #expect(off.updatedConfig("{}") == nil)

    let token = "abcDEF123-_abcDEF123-_abcDEF123"
    let model = ClientSetupModel(serverURL: URL(string: "http://127.0.0.1:4100/mcp"), token: token)
    #expect(model.problem == nil)
    #expect(model.clients == [.claudeCode, .claudeDesktop, .cursor, .vsCode])
    let shown = try #require(model.displayedGuide)
    #expect(!shown.artifacts.contains { $0.text.contains(token) })
    #expect(model.copyText(at: 0)?.contains(token) == true)
    #expect(model.copyText(at: 99) == nil)
    model.revealsToken = true
    #expect(model.displayedGuide?.artifacts.first?.text.contains(token) == true)
    #expect(!model.canUpdateConfigFile)  // Claude Code is set up with a command

    model.client = .cursor
    #expect(model.canUpdateConfigFile)
    let merged = try #require(model.updatedConfig(#"{"mcpServers": {"other": {"url": "x"}}}"#))
    #expect(merged.needsWrite && merged.text.contains("other") && merged.text.contains("127.0.0.1:4100"))
    #expect(model.fileResult == .success(.notConfigured))
    #expect(model.updatedConfig("{ not json") == nil)
    guard case .failure = model.fileResult else {
        Issue.record("expected a failure")
        return
    }
    model.fileFailed(CocoaError(.fileWriteNoPermission))

    // The file flow: a read error never becomes an empty file that wipes the user's other servers.
    let files = FakeTextFiles()
    let withFiles = ClientSetupModel(serverURL: URL(string: "http://127.0.0.1:4100/mcp"), token: token, files: files)
    withFiles.client = .cursor
    let url = URL(fileURLWithPath: "/tmp/mcp.json")
    files.contents[url] = #"{"mcpServers": {"other": {"url": "x"}}}"#
    withFiles.addToFile(at: url)
    #expect(files.contents[url]?.contains("other") == true && files.contents[url]?.contains("tallhorn") == true)
    withFiles.addToFile(at: url)
    #expect(withFiles.fileResult == .success(.configured) && files.writes == 1)
    let missing = URL(fileURLWithPath: "/tmp/new.json")
    withFiles.addToFile(at: missing)
    #expect(files.contents[missing]?.contains("tallhorn") == true)
    files.readError = CocoaError(.fileReadInapplicableStringEncoding)
    withFiles.addToFile(at: url)
    #expect(files.writes == 2)
    guard case .failure? = withFiles.fileResult else {
        Issue.record("expected a read failure")
        return
    }
    files.readError = nil
    files.writeError = CocoaError(.fileWriteNoPermission)
    withFiles.addToFile(at: URL(fileURLWithPath: "/tmp/other.json"))
    guard case .failure? = withFiles.fileResult else {
        Issue.record("expected a write failure")
        return
    }
    let local = LocalTextFiles()
    let temporary = FileManager.default.temporaryDirectory.appending(path: "bison-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: temporary) }
    #expect(try local.read(temporary) == nil)
    try local.write("{}", to: temporary)
    #expect(try local.read(temporary) == "{}")
    #expect(model.fileResult.map { if case .failure(let p) = $0 { p.title } else { "" } } == "Couldn't update the file")

    let bad = ClientSetupModel(serverURL: URL(string: "http://127.0.0.1:1/mcp"), token: "bad token\r\n")
    #expect(bad.problem != nil)
}

// MARK: - Agent levels in the connection editor (MCP-04)

@Test("production connections offer agent levels up to Read and save at most Read", .spec("MCP-04"))
func editorAgentLevels() {
    let editor = ConnectionEditorModel()
    editor.agentLevel = .readWrite
    #expect(editor.availableAgentLevels == AgentLevel.allCases)
    #expect(editor.effectiveAgentLevel == .readWrite)
    editor.environment = .production
    #expect(editor.availableAgentLevels == [.blocked, .showInApp, .read])
    #expect(editor.effectiveAgentLevel == .read)
}

// MARK: - tallhorn:// links (MCP-15)

@Test("tallhorn://open and tallhorn://tab navigate at once; bad links explain themselves", .spec("MCP-15"))
func linksNavigate() async throws {
    let (workspace, id, _) = makeWorkspace()
    await workspace.open(
        try #require(URL(string: "tallhorn://open?connection=\(id.uuidString)&db=qa_shop&coll=orders")))
    #expect(workspace.selection == .section(id, database: "qa_shop", collection: "orders", .documents))
    #expect(workspace.node(id)?.state == .connected)
    let tab = try #require(workspace.activeTab)
    await workspace.open(try #require(URL(string: "tallhorn://open?connection=\(id.uuidString)&db=qa_shop")))
    #expect(workspace.selection == .database(id, "qa_shop"))
    await workspace.open(try #require(URL(string: "tallhorn://open?connection=\(id.uuidString)")))
    #expect(workspace.selection == .connection(id))
    await workspace.open(try #require(URL(string: "tallhorn://tab/\(tab.id.uuidString)")))
    #expect(workspace.activeTabID == tab.id)

    await workspace.open(try #require(URL(string: "tallhorn://tab/\(UUID().uuidString)")))
    #expect(workspace.problem?.title == "That tab is closed")
    workspace.problem = nil
    await workspace.open(try #require(URL(string: "tallhorn://open?connection=\(UUID().uuidString)")))
    #expect(workspace.problem?.title == "Unknown connection")
    workspace.problem = nil
    await workspace.open(try #require(URL(string: "tallhorn://nowhere")))
    #expect(workspace.problem?.title == "Can't open this Tallhorn link")
}

@Test("prefill links wait for confirmation and never run the query", .spec("MCP-15"))
func linksPrefill() async throws {
    let (workspace, id, connector) = makeWorkspace()
    let query = try BisonURL.prefillQuery(
        QueryPrefill(
            namespace: BisonNamespace(connectionID: id, database: "qa_shop", collection: "orders"),
            draft: QueryDraft(filter: #"{ $where: "1" }"#)))
    await workspace.open(query)
    let pending = try #require(workspace.pendingLink)
    #expect(pending.destination == "Local · qa_shop.orders")
    #expect(pending.text == #"filter: { $where: "1" }"#)
    #expect(pending.mentionsServerSideJavaScript)
    #expect(workspace.tabs.isEmpty)
    workspace.cancelPendingLink()
    #expect(workspace.pendingLink == nil && workspace.tabs.isEmpty)

    // Switching tabs while the connection opens doesn't redirect the prefill.
    workspace.selection = .collection(id, database: "qa_shop", name: "users")
    let other = try #require(workspace.activeTabID)
    connector.holdNextConnect()
    await workspace.open(query)
    async let confirmed: Void = workspace.confirmPendingLink()
    try await waitWhile { !connector.isHoldingConnect }
    workspace.activate(other)
    connector.releaseConnect()
    await confirmed
    let tab = try #require(workspace.tabs.first { $0.title == "orders" })
    #expect(workspace.documents(for: try #require(workspace.tabs.first { $0.id == other }))?.draft.filter == "")
    #expect(workspace.documents(for: tab)?.draft.filter == #"{ $where: "1" }"#)
    #expect(connector.calls.finds.isEmpty)  // filled in, not run

    let pipeline = try BisonURL.prefillPipeline(
        PipelinePrefill(
            namespace: BisonNamespace(connectionID: id, database: "qa_shop", collection: "users"),
            pipeline: #"[{ $match: { a: 1 } }]"#))
    await workspace.open(pipeline)
    #expect(workspace.pendingLink?.mentionsServerSideJavaScript == false)
    await workspace.confirmPendingLink()
    #expect(workspace.activeTab?.section == .aggregation)
    #expect(workspace.activeTab.flatMap { workspace.aggregation(for: $0) }?.draft.stages.count == 1)
    await workspace.confirmPendingLink()  // nothing pending: no-op

    await workspace.open(
        try BisonURL.prefillQuery(
            QueryPrefill(
                namespace: BisonNamespace(connectionID: UUID(), database: "d", collection: "c"), draft: QueryDraft())))
    #expect(workspace.pendingLink == nil && workspace.problem?.title == "Unknown connection")
}

private final class FakeTextFiles: TextFileClient, @unchecked Sendable {
    // Test-only: used from one test on the main actor.
    var contents: [URL: String] = [:]
    var readError: (any Error)?
    var writeError: (any Error)?
    var writes = 0

    func read(_ url: URL) throws -> String? {
        if let readError { throw readError }
        return contents[url]
    }

    func write(_ text: String, to url: URL) throws {
        if let writeError { throw writeError }
        writes += 1
        contents[url] = text
    }
}

@Test("Add to File writes Tallhorn's entry, keeps other servers, and reports write failures", .spec("MCP-14"))
func clientSetupAddsToFile() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("bison-client-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let model = ClientSetupModel(
        serverURL: URL(string: "http://127.0.0.1:4100/mcp"), token: "abcDEF123-_abcDEF123-_abcDEF123")
    model.client = .cursor

    let file = directory.appendingPathComponent("mcp.json")
    try #"{"mcpServers": {"other": {"url": "x"}}}"#.write(to: file, atomically: true, encoding: .utf8)
    model.addToFile(at: file)
    let written = try String(contentsOf: file, encoding: .utf8)
    #expect(written.contains("other") && written.contains("127.0.0.1:4100"))
    #expect(model.fileResult == .success(.notConfigured))

    // Already set up: reported as such, the file isn't touched.
    let modified = try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date
    model.addToFile(at: file)
    #expect(model.fileResult == .success(.configured))
    #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date == modified)

    // A missing file starts empty; a destination that can't be written is reported.
    let fresh = directory.appendingPathComponent("new.json")
    model.addToFile(at: fresh)
    #expect(try String(contentsOf: fresh, encoding: .utf8).contains("mcpServers"))
    model.addToFile(at: directory.appendingPathComponent("missing-folder/mcp.json"))
    #expect(model.fileResult.map { if case .failure(let p) = $0 { p.title } else { "" } } == "Couldn't update the file")
}

@Test("the activity log's decision menu and CSV export, including a failed write", .spec("MCP-41"))
func auditLogExport() async throws {
    let store = AuditStore(database: try AppDatabase.inMemory(migrations: AuditStore.migrations))
    _ = try await store.append(
        AuditRecord(
            timestamp: Date(), clientName: "Claude Code", transport: "http", method: "tools/call", tool: "find",
            decision: .allowed))
    let model = AuditLogModel(store: store)
    model.setDecision(.allowed, shown: true)
    model.setDecision(.error, shown: true)
    model.setDecision(.error, shown: false)
    #expect(model.decisionFilter == [.allowed])

    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("bison-audit-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    await model.exportCSV(to: directory.appendingPathComponent("missing/activity.csv"))
    #expect(model.exportProblem?.hasPrefix("Couldn't export") == true)
    let file = directory.appendingPathComponent("activity.csv")
    await model.exportCSV(to: file)
    #expect(model.exportProblem == nil)
    #expect(try String(contentsOf: file, encoding: .utf8).contains("Claude Code"))
}

@Test("agents list, build, change, remove and delete dashboards through the app", .spec("DSH-07"))
func driverDashboards() async throws {
    let (workspace, id, _) = makeWorkspace()
    let store = InMemoryDashboards([
        "Ops": Dashboard(
            title: "Ops",
            widgets: [
                DashboardWidget(
                    id: "a", title: "Orders", kind: .metric(MetricSpec()),
                    source: DataSource(connection: "local", database: "qa_shop", query: "db.orders.countDocuments({})")),
                DashboardWidget(id: "b", title: "Notes", kind: .text("x"), source: nil),
            ])
    ])
    let dashboards = DashboardsModel(workspace: workspace, library: DashboardLibrary(store: store))
    var activations = 0
    let controller = WorkspaceAppController(
        driver: WorkspaceAppDriver(workspace: workspace, dashboards: dashboards) {
            activations += 1
            return true
        })

    let listed = await controller.dashboards()
    #expect(listed.map(\.id) == ["Ops"])
    #expect(listed.first?.widgets.map(\.widget.id) == ["a", "b"])
    #expect(listed.first?.widgets.first?.connectionID == id.uuidString)  // "local" matches "Local" by name
    #expect(listed.first?.widgets.last?.connectionID == nil)

    #expect(try await controller.openDashboard(checkedDashboard("Ops", in: controller), activate: true))
    #expect(workspace.selection == .dashboard("Ops") && activations == 1)
    let nope = AppDashboard(id: "nope", title: "Nope", widgets: [])
    await #expect(throws: AppControlError.self) { _ = try await controller.openDashboard(nope, activate: false) }

    // Create, rename, set refresh.
    let created = try await controller.saveDashboard(nil, title: "Agent Board", refresh: .fiveMinutes, activate: false)
    #expect(created.created && created.dashboardID == "Agent Board" && !created.activated)
    #expect(try await store.load("Agent Board").refresh == .fiveMinutes)
    let renamed = try await controller.saveDashboard(
        checkedDashboard("Agent Board", in: controller), title: "Board", refresh: nil, activate: true)
    #expect(!renamed.created && renamed.activated)
    #expect(try await store.load("Agent Board").title == "Board")
    // Edits made in the open dashboard are what agents read back.
    #expect(await controller.dashboards().first { $0.id == "Agent Board" }?.title == "Board")

    // Add (on the connection its name means: no name is bound), change and move widgets.
    let widget = DashboardWidget(
        title: "Paid", kind: .metric(MetricSpec()),
        source: DataSource(connection: "Local", database: "qa_shop", query: "db.orders.countDocuments({})"))
    let added = try await controller.saveDashboardWidget(
        widget, connectionID: id.uuidString, to: checkedDashboard("Ops", in: controller), newTitle: nil, position: 0,
        activate: false)
    #expect(!added.created && added.dashboardID == "Ops")
    #expect(try await store.load("Ops").widgets.map(\.title) == ["Paid", "Orders", "Notes"])
    #expect(dashboards.library.bindings.connections.isEmpty)
    var changed = widget
    changed.title = "Paid orders"
    _ = try await controller.saveDashboardWidget(
        changed, connectionID: nil, to: checkedDashboard("Ops", in: controller), newTitle: nil, position: 2,
        activate: false)
    #expect(try await store.load("Ops").widgets.map(\.title) == ["Orders", "Notes", "Paid orders"])
    let fresh = try await controller.saveDashboardWidget(
        DashboardWidget(title: "More", kind: .text("x"), source: nil), connectionID: nil, to: nil, newTitle: "New",
        position: nil, activate: false)
    #expect(fresh.created && fresh.dashboardID == "New")

    // Remove a widget, delete a dashboard.
    #expect(
        try await controller.removeDashboardWidget("b", from: checkedDashboard("Ops", in: controller), activate: true))
    #expect(try await store.load("Ops").widgets.map(\.id).contains("b") == false)
    let ops = try await checkedDashboard("Ops", in: controller)
    await #expect(throws: AppControlError.self) {
        _ = try await controller.removeDashboardWidget("b", from: ops, activate: false)
    }
    try await controller.deleteDashboard("New")
    #expect(try await store.list().map(\.id).contains("New") == false)
    await #expect(throws: AppControlError.self) { try await controller.deleteDashboard("New") }
    await #expect(throws: AppControlError.self) {
        _ = try await controller.saveDashboardWidget(
            widget, connectionID: UUID().uuidString, to: ops, newTitle: nil, position: nil, activate: false)
    }
    await #expect(throws: AppControlError.self) {
        _ = try await controller.saveDashboard(nope, title: "x", refresh: nil, activate: false)
    }

    // Without dashboards the app says so.
    let bare = WorkspaceAppController(driver: WorkspaceAppDriver(workspace: workspace))
    #expect(await bare.dashboards().isEmpty)
    await #expect(throws: AppControlError.self) { _ = try await bare.openDashboard(ops, activate: false) }
    await #expect(throws: AppControlError.self) {
        _ = try await bare.saveDashboard(nil, title: "x", refresh: nil, activate: false)
    }
    await #expect(throws: AppControlError.self) { try await bare.deleteDashboard("Ops") }
}
