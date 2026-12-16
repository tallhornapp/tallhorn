import BisonDomain
import BisonTestSupport
import Foundation
import Observation
import SuiteCore
import SuiteKeychain
import SuiteTestSupport
import Synchronization
import Testing

@testable import BisonFeatures

private let bastion = SSHSettings(host: "bastion.example.com", username: "deploy")
private let bastionKey = FakeSSHTunnelOpener.key(host: "bastion.example.com", port: 22)

/// A saved connection "Prod" through SSH whose server key no one trusted yet.
@MainActor
private struct Untrusted {
    let model: WorkspaceModel
    let repository: StoredConnectionRepository
    let tunnels = FakeSSHTunnelOpener()
    let files = FakeConnectionFileAccess()
    let connector = ScriptedDatabaseConnector()
    let id: UUID

    init(
        ssh: SSHSettings = bastion, fileBookmarks: [String: Data] = [:], environment: ConnectionEnvironment = .none
    ) throws {
        repository = try StoredConnectionRepository.inMemory()
        let profile = ConnectionProfile(
            name: "Prod", uri: "mongodb://db.internal:27017", environment: environment, agentLevel: .read,
            fileBookmarks: fileBookmarks, ssh: ssh)
        try repository.save(profile, password: .keep, ssh: SSHSecretChanges(password: .set("pw")))
        id = profile.id
        model = WorkspaceModel(
            connections: try repository.loadAll(), connector: connector, repository: repository, fileAccess: files,
            tunnels: tunnels)
    }

    var node: ConnectionNode? { model.node(id) }
}

private func expectNotChecked(_ node: ConnectionNode?, sourceLocation: SourceLocation = #_sourceLocation) {
    guard case .failed(let problem)? = node?.state else {
        Issue.record("expected a failure, got \(String(describing: node?.state))", sourceLocation: sourceLocation)
        return
    }
    #expect(problem.title == "SSH server key not checked yet", sourceLocation: sourceLocation)
    #expect(
        problem.message == "Connect to “Prod” from the sidebar to check its SSH server's key.",
        sourceLocation: sourceLocation)
    #expect(node?.sshFailure == .hostKeyNotChecked, sourceLocation: sourceLocation)
}

// MARK: Who may ask (SA3)

@Test(
    "a tallhorn://open link never asks about a new key: it fails, saying to connect from the sidebar",
    .spec("CONN-16", "MCP-15"), .timeLimit(.minutes(3)))
func linkNeverAsks() async throws {
    let w = try Untrusted()
    await w.model.open(.open(try BisonLocation(connectionID: w.id)))
    expectNotChecked(w.node)
    #expect(w.model.hostKeyPrompts.isEmpty && w.connector.calls.connect == 0)
    #expect(w.model.selectionInitiator == .link)

    // The user's own connect asks.
    let attempt = Task { await w.model.connect(w.id) }
    try await waitUntil { w.model.hostKeyPrompt(on: .mainWindow) != nil }
    w.model.answerHostKey(try #require(w.model.hostKeyPrompt(on: .mainWindow)).id, trust: true)
    await attempt.value
    #expect(w.node?.state == .connected && w.node?.sshFailure == nil)
}

@Test(
    "a dashboard refreshing on its own never asks about a new key, even after the user declined it",
    .spec("CONN-16", "DSH-04"), .timeLimit(.minutes(3)))
func autoRefreshNeverAsks() async throws {
    let w = try Untrusted()
    let clock = TestClock()
    let store = InMemoryDashboards()
    let widget = DashboardWidget(
        id: "m", title: "Orders", kind: .metric(MetricSpec()),
        source: DataSource(
            connection: "Prod", database: "shop", collection: "orders", query: "db.orders.countDocuments({})"))
    let dashboard = Dashboard(title: "Ops", refresh: .oneMinute, widgets: [widget])
    try await store.save(dashboard, id: "ops")
    let model = DashboardModel(
        id: "ops", dashboard: dashboard, workspace: w.model, library: DashboardLibrary(store: store), clock: clock)
    let refreshing = Task { await model.autoRefresh() }
    await clock.waitForSleepers()
    clock.advance(by: .seconds(60))
    try await waitUntil { if case .failed = model.state(of: widget) { true } else { false } }
    guard case .failed(let problem) = model.state(of: widget) else { return }
    #expect(problem.message == "Connect to “Prod” from the sidebar to check its SSH server's key.")
    #expect(w.model.hostKeyPrompts.isEmpty)

    // The next refresh doesn't ask either. (The run's state is read first: the wait is checked again as it changes.)
    await clock.waitForSleepers()
    clock.advance(by: .seconds(60))
    try await waitUntil { !model.isRunning && w.tunnels.requests.count == 2 }
    #expect(w.model.hostKeyPrompts.isEmpty)
    refreshing.cancel()
    await refreshing.value

    // Refreshing by hand is the user's: it asks.
    model.run()
    try await waitUntil { w.model.hostKeyPrompt(on: .mainWindow) != nil }
    w.model.withdrawHostKeyQuestions(on: .mainWindow)
    await model.settled()
}

@Test(
    "a dashboard whose file changed outside Tallhorn runs again without asking about a new key",
    .spec("CONN-16", "DSH-01"), .timeLimit(.minutes(3)))
func fileChangeNeverAsks() async throws {
    let w = try Untrusted()
    let store = InMemoryDashboards()
    let dashboard = Dashboard(title: "Ops")
    try await store.save(dashboard, id: "ops")
    let model = DashboardModel(
        id: "ops", dashboard: dashboard, workspace: w.model, library: DashboardLibrary(store: store))
    // A git pull adds a widget on the untrusted connection.
    let widget = DashboardWidget(
        id: "m", title: "Orders", kind: .metric(MetricSpec()),
        source: DataSource(
            connection: "Prod", database: "shop", collection: "orders", query: "db.orders.countDocuments({})"))
    try await store.save(Dashboard(title: "Ops", widgets: [widget]), id: "ops")
    try await model.reloadFromDisk()
    await model.settled()
    #expect(model.dashboard.widgets.map(\.id) == ["m"])
    guard case .failed(let problem) = model.state(of: widget) else {
        Issue.record("expected the widget to fail")
        return
    }
    #expect(problem.title == "SSH server key not checked yet" && w.model.hostKeyPrompts.isEmpty)
}

/// Whether a task the test started is over: an end that `waitUntil` can race a question against, so a question asked
/// by mistake fails the test at once instead of holding it until its time limit.
@Observable
private final class Finished {
    var value = false
}

private let ordersCount = DashboardWidget(
    id: "m", title: "Orders", kind: .metric(MetricSpec()),
    source: DataSource(
        connection: "Prod", database: "shop", collection: "orders", query: "db.orders.countDocuments({})"))

/// The open dashboard's run ends without asking anything: its widget says to connect from the sidebar.
@MainActor
private func expectRunsWithoutAsking(
    _ dashboards: DashboardsModel, _ w: Untrusted, sourceLocation: SourceLocation = #_sourceLocation
) async throws {
    let model = try #require(dashboards.current, sourceLocation: sourceLocation)
    try await waitUntil { !model.isRunning || !w.model.hostKeyPrompts.isEmpty }
    #expect(w.model.hostKeyPrompts.isEmpty, sourceLocation: sourceLocation)
    w.model.withdrawHostKeyQuestions(on: .mainWindow)  // one asked by mistake would hold the run
    await model.settled()
    guard case .failed(let problem) = model.state(of: ordersCount) else {
        Issue.record("expected the widget to fail", sourceLocation: sourceLocation)
        return
    }
    #expect(problem.title == "SSH server key not checked yet", sourceLocation: sourceLocation)
}

@Test(
    "a dashboard an agent selected opens later on the agent's behalf, even from Reload: no question about a new key",
    .spec("CONN-16", "DSH-07"), .timeLimit(.minutes(3)))
func agentSelectedDashboardNeverAsks() async throws {
    let w = try Untrusted()
    let root = FileManager.default.temporaryDirectory.appending(
        path: "bison-ssh-dash-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: root) }
    let folder = root.appending(path: "Dashboards", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let file = folder.appending(path: "ops.dashboard.json")
    let library = DashboardLibrary(
        settingsURL: root.appending(path: "Dashboards.json"), defaultFolder: folder, usesTrash: false)
    await library.ready()
    let dashboards = DashboardsModel(workspace: w.model, library: library)
    let ops = Dashboard(title: "Ops", widgets: [ordersCount])

    // An agent selected it while a merge had left its file unreadable: the window's open, on the agent's behalf
    // (MainWindow), fails.
    try Data("<<<<<<< HEAD\n".utf8).write(to: file)
    ConnectInitiator.$current.withValue(.agent) { w.model.selection = .dashboard("ops") }
    await ConnectInitiator.$current.withValue(w.model.selectionInitiator) { await dashboards.openSelection() }
    #expect(dashboards.current == nil && dashboards.openProblem != nil)

    // Fixed: Reload, from a plain task, opens it and runs it for the agent who selected it.
    try DashboardFile.encode(ops).write(to: file)
    await Task { await dashboards.reload() }.value
    try await expectRunsWithoutAsking(dashboards, w)

    // Broken and fixed again: an open from a plain task runs it for the agent too.
    try Data("{".utf8).write(to: file)
    await dashboards.reload()
    #expect(dashboards.current == nil && dashboards.openProblem != nil)
    try DashboardFile.encode(ops).write(to: file)
    await Task { await dashboards.openSelection() }.value
    try await expectRunsWithoutAsking(dashboards, w)
    #expect(w.tunnels.requests.count == 2)  // each run tried, and neither asked
}

@Test(
    "a widget builder an agent's action brought back doesn't connect until the user acts in it",
    .spec("CONN-16", "DSH-08"), .timeLimit(.minutes(3)))
func resumedBuilderWaitsForTheUser() async throws {
    let w = try Untrusted()
    let store = InMemoryDashboards(["ops": Dashboard(title: "Ops"), "other": Dashboard(title: "Other")])
    let dashboards = DashboardsModel(workspace: w.model, library: DashboardLibrary(store: store))
    // The user opens Ops and starts adding a widget, on Prod.
    w.model.selection = .dashboard("ops")
    await dashboards.openSelection()
    try #require(dashboards.current).beginAddingWidget()
    let draft = try #require(dashboards.current?.builder?.draft)
    #expect(draft.connection == "Prod")
    // An agent opens another dashboard (the widget is put aside), then Ops again: the builder comes back for it.
    for id in ["other", "ops"] {
        await ConnectInitiator.$current.withValue(.agent) {
            w.model.selection = .dashboard(id)
            await dashboards.openSelection()
        }
    }
    let builder = try #require(dashboards.current?.builder)
    #expect(builder.draft == draft)

    // Its sheet starts it: nothing connects, so nothing asks.
    let started = Finished()
    let starting = Task {
        await builder.start()
        started.value = true
    }
    try await waitUntil { started.value || builder.hostKeyPrompt != nil }
    #expect(builder.hostKeyPrompt == nil && w.model.hostKeyPrompts.isEmpty)
    w.model.withdrawHostKeyQuestions(on: .sheet(builder.id))  // one asked by mistake would hold the start
    await starting.value
    #expect(w.tunnels.requests.isEmpty && w.node?.state == .disconnected)

    // The user picks a database in the sheet: now it connects, and asks there.
    let choosing = Task { await builder.chooseDatabase("shop") }
    try await waitUntil { builder.hostKeyPrompt != nil }
    builder.answerHostKey(try #require(builder.hostKeyPrompt), trust: true)
    await choosing.value
    #expect(w.node?.state == .connected)
    builder.stop()
}

/// What the user can do in a widget builder's sheet that needs its connection.
nonisolated enum BuilderAction: String, CaseIterable, Sendable {
    case chooseConnection, chooseDatabase, chooseCollection
}

@Test(
    "whatever the user does in a builder they didn't open that needs its connection connects, asking in its sheet",
    .spec("CONN-16", "DSH-08"), .timeLimit(.minutes(3)), arguments: BuilderAction.allCases)
func actingInTheBuilderConnects(_ action: BuilderAction) async throws {
    let w = try Untrusted(environment: .production)
    let builder = WidgetBuilderModel(
        draft: WidgetDraft(after: nil), workspace: w.model, resolve: { _ in w.id }, initiator: .agent,
        clock: TestClock(), now: { Date(timeIntervalSince1970: 0) })
    await builder.start()
    #expect(w.tunnels.requests.isEmpty)

    let acted = Finished()
    let acting = Task {
        switch action {
        case .chooseConnection: await builder.chooseConnection(w.id)
        case .chooseDatabase: await builder.chooseDatabase("shop")
        case .chooseCollection: await builder.chooseCollection("orders")
        }
        acted.value = true
    }
    try await waitUntil { acted.value || builder.hostKeyPrompt != nil }
    let prompt = try #require(builder.hostKeyPrompt)
    #expect(prompt.surface == .sheet(builder.id))
    builder.answerHostKey(prompt, trust: false)
    await acting.value
    builder.stop()
}

@Test(
    "confirming a tallhorn://query prefill never asks about a new key: the link's connect fails, saying to use the sidebar",
    .spec("CONN-16", "MCP-15"), .timeLimit(.minutes(3)))
func confirmedPrefillNeverAsks() async throws {
    let w = try Untrusted()
    let namespace = try BisonNamespace(connectionID: w.id, database: "shop", collection: "orders")
    await w.model.open(
        try BisonURL.prefillQuery(QueryPrefill(namespace: namespace, draft: QueryDraft(filter: "{ a: 1 }"))))
    #expect(w.model.pendingLink != nil)
    // The user confirms the text in the sheet; what the link opens and connects is still the link's.
    let confirmed = Finished()
    let confirming = Task {
        await w.model.confirmPendingLink()
        confirmed.value = true
    }
    try await waitUntil { confirmed.value || !w.model.hostKeyPrompts.isEmpty }
    #expect(w.model.hostKeyPrompts.isEmpty)
    w.model.withdrawHostKeyQuestions(on: .mainWindow)  // one asked by mistake would hold the confirmation
    await confirming.value
    expectNotChecked(w.node)
    #expect(w.model.selectionInitiator == .link && w.connector.calls.connect == 0)
}

@Test(
    "the user's connect that joins one which couldn't ask tries again, and asks", .spec("CONN-16"),
    .timeLimit(.minutes(3)))
func userJoinsAnAgentAttempt() async throws {
    let w = try Untrusted()
    w.tunnels.holdNextOpen()
    let agent = Task { await w.model.connect(w.id, initiator: .agent) }
    await w.tunnels.waitUntilHolding()
    let user = Task { await w.model.connect(w.id, initiator: .user) }
    w.tunnels.release()
    await agent.value
    try await waitUntil { w.model.hostKeyPrompt(on: .mainWindow) != nil }
    #expect(w.tunnels.requests.count == 2)
    w.model.answerHostKey(try #require(w.model.hostKeyPrompt(on: .mainWindow)).id, trust: true)
    await user.value
    #expect(w.node?.state == .connected)
}

// MARK: Where questions show (SA3)

@Test(
    "the editor shows only its own test's question, never the main window's", .spec("CONN-16"),
    .timeLimit(.minutes(3)))
func editorShowsOnlyItsOwnQuestion() async throws {
    let w = try Untrusted()
    w.model.beginNewConnection()
    let editor = try #require(w.model.editor)
    let attempt = Task { await w.model.connect(w.id) }
    try await waitUntil { w.model.hostKeyPrompt(on: .mainWindow) != nil }
    #expect(w.model.hostKeyPrompt(on: .sheet(editor.id)) == nil)
    // Closing the editor doesn't take the window's question with it.
    w.model.cancelEditor()
    #expect(w.model.hostKeyPrompt(on: .mainWindow) != nil)
    w.model.answerHostKey(try #require(w.model.hostKeyPrompt(on: .mainWindow)).id, trust: false)
    await attempt.value
}

@MainActor
private func builder(on w: Untrusted) -> WidgetBuilderModel {
    WidgetBuilderModel(
        draft: WidgetDraft(after: nil), workspace: w.model, resolve: { _ in w.id }, clock: TestClock(),
        now: { Date(timeIntervalSince1970: 0) })
}

@Test(
    "the widget builder asks about a new key in its own sheet, and trusting it connects", .spec("CONN-16", "DSH-08"),
    .timeLimit(.minutes(3)))
func widgetBuilderAsksItself() async throws {
    let w = try Untrusted()
    let builder = builder(on: w)
    let starting = Task { await builder.start() }
    try await waitUntil { builder.hostKeyPrompt != nil }
    let prompt = try #require(builder.hostKeyPrompt)
    #expect(prompt.surface == .sheet(builder.id) && w.model.hostKeyPrompt(on: .mainWindow) == nil)
    builder.answerHostKey(prompt, trust: true)
    await starting.value
    #expect(w.node?.state == .connected && w.node?.profile.ssh?.trustedHostKey == bastionKey)
    builder.stop()
}

@Test(
    "closing the widget builder withdraws its question: declined, nothing trusted", .spec("CONN-16", "DSH-08"),
    .timeLimit(.minutes(3)))
func closingTheBuilderWithdrawsItsQuestion() async throws {
    let w = try Untrusted()
    let builder = builder(on: w)
    let starting = Task { await builder.start() }
    try await waitUntil { builder.hostKeyPrompt != nil }
    builder.stop()
    #expect(builder.hostKeyPrompt == nil && w.model.hostKeyPrompts.isEmpty)
    await starting.value
    guard case .failed(let problem)? = w.node?.state else {
        Issue.record("expected the connection to fail")
        return
    }
    #expect(problem.title == "SSH host key not trusted")
    #expect(try w.repository.loadAll().first?.ssh?.trustedHostKey == nil)
}

// MARK: Trusted keys (SA6)

@Test(
    "a trusted key that can't be read fails closed with a clear message; forgetting it asks again",
    .spec("CONN-16"), .timeLimit(.minutes(3)))
func unreadableTrustedKey() async throws {
    var unreadable = bastion
    unreadable.hasUnreadableTrustedHostKey = true
    let w = try Untrusted(ssh: unreadable)
    #expect(try w.repository.loadAll().first?.ssh?.hasUnreadableTrustedHostKey == true)  // kept as such when saved
    await w.model.connect(w.id)
    guard case .failed(let problem)? = w.node?.state else {
        Issue.record("expected a failure")
        return
    }
    #expect(problem.title == "Tallhorn can't read the trusted SSH host key")
    #expect(problem.recoverySuggestion?.contains("Forget") == true)
    #expect(w.node?.sshFailure == .failed && w.model.hostKeyPrompts.isEmpty)

    w.model.beginEditing(w.id)
    let editor = try #require(w.model.editor)
    #expect(editor.ssh.hasUnreadableTrustedHostKey)
    editor.forgetHostKey()
    #expect(!editor.ssh.hasUnreadableTrustedHostKey)
    #expect(await w.model.commitEditor())
    #expect(try w.repository.loadAll().first?.ssh?.hasUnreadableTrustedHostKey == false)
    let attempt = Task { await w.model.connect(w.id) }
    try await waitUntil { w.model.hostKeyPrompt(on: .mainWindow) != nil }
    w.model.answerHostKey(try #require(w.model.hostKeyPrompt(on: .mainWindow)).id, trust: true)
    await attempt.value
    #expect(w.node?.state == .connected)
}

@Test(
    "a key trusted while the connection was being deleted doesn't bring it back", .spec("CONN-16"),
    .timeLimit(.minutes(3)))
func trustDuringDelete() async throws {
    let w = try Untrusted()
    let attempt = Task { await w.model.connect(w.id) }
    try await waitUntil { w.model.hostKeyPrompt(on: .mainWindow) != nil }
    let prompt = try #require(w.model.hostKeyPrompt(on: .mainWindow))
    // The user trusts the key just as the delete is finishing (its row already gone).
    w.model.connectionDeleted = { _ in
        w.model.answerHostKey(prompt.id, trust: true)
        await Task.yield()
    }
    await w.model.confirmDelete(w.id)
    await attempt.value
    #expect(try w.repository.loadAll().isEmpty && w.model.connections.isEmpty)
}

@Test(
    "nothing connects a connection while it's being deleted, so nothing saves it again", .spec("CONN-16"),
    .timeLimit(.minutes(3)))
func connectDuringDelete() async throws {
    var key = bastion
    key.trustedHostKey = bastionKey
    key.authentication = .privateKey
    key.keyFilePath = "/Users/me/.ssh/id_work"
    let w = try Untrusted(
        ssh: key, fileBookmarks: ["/Users/me/.ssh/id_work": FakeConnectionFileAccess.bookmark("/Users/me/.ssh/id_work")]
    )
    // A moved key file would be saved with its new place once connected: the save that would put the row back.
    w.files.move("/Users/me/.ssh/id_work", to: "/Users/me/keys/id_work")
    w.model.connectionDeleted = { id in await w.model.connect(id) }
    await w.model.confirmDelete(w.id)
    #expect(try w.repository.loadAll().isEmpty && w.model.connections.isEmpty)
    #expect(w.tunnels.requests.isEmpty && w.connector.calls.connect == 0)
}
