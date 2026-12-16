import BisonDomain
import BisonMCP
import BisonTestSupport
import Foundation
import MCPAudit
import MCPCore
import MCPWire
import SuiteCore
import SuiteSSH
import SuiteStorage
import SuiteTestSupport
import Synchronization
import Testing

@testable import BisonDriver
@testable import BisonFeatures

/// Names and paths from the SSH layer that agents must never read (MCP-36): the config alias, the `HostName` and
/// `User` it resolves to, the key file's path, and anything of how to replace a key.
private let leaks = [
    "workbastion", "bastion-7.corp.acme.internal", "alice.smith", "/Users/x/.ssh", "Edit Connection", "SHA256:",
    "trusted key",
]

private let tunnelFailed = "The SSH tunnel for “Prod” couldn't open. The user can see why in Tallhorn."
private let keyNotChecked =
    "Tallhorn hasn't checked the SSH server key for “Prod” yet. Ask the user to connect to it in Tallhorn once."

/// A config alias (resolving, in the user's config, to another HostName and User), an empty user in the form, and no
/// trusted key.
private let aliased = SSHSettings(host: "workbastion", username: "", configFilePath: "/Users/x/.ssh/config")
private let allQueryID = UUID()

/// Bison's real MCP server, over a workspace whose connection "Prod" goes through SSH (unless `ssh` is nil).
@MainActor
private struct AgentStack {
    let workspace: WorkspaceModel
    let tunnels: FakeSSHTunnelOpener
    let server: MCPServer
    let id: UUID

    init(
        ssh: SSHSettings? = aliased, uri: String = "mongodb://db.internal:27017",
        fileAccess: any ConnectionFileAccess = FakeConnectionFileAccess(),
        connector: ScriptedDatabaseConnector = ScriptedDatabaseConnector()
    ) throws {
        let profile = ConnectionProfile(name: "Prod", uri: uri, agentLevel: .read, ssh: ssh)
        id = profile.id
        tunnels = FakeSSHTunnelOpener()
        workspace = WorkspaceModel(
            connections: [profile], connector: connector, fileAccess: fileAccess, tunnels: tunnels)
        let savedQueries = InMemorySavedQueries([SavedQuery(id: allQueryID, name: "All", scope: .global, text: "{}")])
        var preferences = AgentPreferences()
        preferences.isEnabled = true
        let directory = WorkspaceDirectory(workspace: workspace) { preferences }
        let builder = QueryBuilderModel(workspace: workspace, store: savedQueries)
        let controller = WorkspaceAppController(
            driver: WorkspaceAppDriver(workspace: workspace, queryBuilder: builder))
        server = try BisonMCPServerFactory.make(
            directory: directory, appController: controller,
            auditStore: AuditStore(database: try AppDatabase.inMemory(migrations: AuditStore.migrations)),
            presenter: DenyAllPresenter(), clock: TestClock(), version: "test", savedQueries: savedQueries
        ).server
    }

    /// A stateless `tools/call`; the whole result as JSON text (its text and `structuredContent` both).
    func call(_ tool: String, _ arguments: [String: JSONValue] = [:]) async -> String {
        var arguments = arguments
        arguments["connection"] = .string(id.uuidString)
        let meta: [String: JSONValue] = [
            MCPMeta.protocolVersionKey: "2026-07-28", MCPMeta.clientCapabilitiesKey: [:],
            MCPMeta.clientInfoKey: ["name": "Claude Code", "version": "2.1"],
        ]
        let params: JSONValue = ["name": .string(tool), "arguments": .object(arguments), "_meta": .object(meta)]
        let reply = await server.handle(
            .request(id: .int(1), method: "tools/call", params: params),
            connection: ConnectionContext(transport: "http", credentialID: "token"))
        guard case .response(_, let result)? = reply.message else { return "no response: \(String(describing: reply))" }
        return result.jsonText
    }
}

/// Every tool an agent can connect with, each after `arrange` set up the failure again (a failure applies once).
@MainActor
private func callEveryConnectingTool(_ stack: AgentStack, arrange: () -> Void) async -> [String: String] {
    let namespace: [String: JSONValue] = ["database": "shop", "collection": "orders"]
    let calls: [(String, [String: JSONValue])] = [
        ("find", namespace), ("open_collection", namespace), ("open_connection", [:]),
        ("run_saved_query", namespace.merging(["id": .string(allQueryID.uuidString)]) { $1 }),
        (
            "open_query_in_builder",
            namespace.merging(["text": "db.orders.find()", "run": true, "activate": false]) { $1 }
        ),
    ]
    var results: [String: String] = [:]
    for (tool, arguments) in calls {
        arrange()
        results[tool] = await stack.call(tool, arguments)
    }
    return results
}

private func expectNothingLeaks(
    _ results: [String: String], says sentence: String, sourceLocation: SourceLocation = #_sourceLocation
) {
    for (tool, result) in results {
        for leak in leaks {
            #expect(!result.contains(leak), "\(tool) leaks \(leak): \(result)", sourceLocation: sourceLocation)
        }
        if tool == "open_connection" {
            #expect(result.contains("\"connected\":false"), "\(tool): \(result)", sourceLocation: sourceLocation)
        } else {
            #expect(result.contains(sentence), "\(tool): \(result)", sourceLocation: sourceLocation)
        }
    }
}

@Test(
    "an SSH server that can't be found reaches agents as one sentence naming only the connection",
    .spec("MCP-36", "CONN-16"), .timeLimit(.minutes(3)))
func hostNotFoundStaysInBison() async throws {
    let stack = try AgentStack()
    let notFound = LiveSSHTunnels.problem(for: .hostNotFound(host: "bastion-7.corp.acme.internal"))
    let results = await callEveryConnectingTool(stack) { stack.tunnels.fail(at: .sshServer, with: notFound) }
    expectNothingLeaks(results, says: tunnelFailed)
    // The user still reads the whole problem in Bison.
    #expect(stack.workspace.node(stack.id)?.state == .failed(notFound))
}

@Test(
    "a refused SSH sign-in reaches agents as the same sentence, never the user name", .spec("MCP-36", "CONN-16"),
    .timeLimit(.minutes(3)))
func signInRefusedStaysInBison() async throws {
    let stack = try AgentStack()
    let refused = LiveSSHTunnels.problem(for: .authenticationFailed(username: "alice.smith"))
    let results = await callEveryConnectingTool(stack) { stack.tunnels.fail(at: .sshServer, with: refused) }
    expectNothingLeaks(results, says: tunnelFailed)
}

@Test(
    "an SSH key file that can't be opened never names its path to agents", .spec("MCP-36", "CONN-16"),
    .timeLimit(.minutes(3)))
func missingKeyFileStaysInBison() async throws {
    var withKey = aliased
    withKey.authentication = .privateKey
    withKey.keyFilePath = "/Users/x/.ssh/k"
    let stack = try AgentStack(ssh: withKey, fileAccess: SecurityScopedConnectionFiles())
    let results = await callEveryConnectingTool(stack) {}
    expectNothingLeaks(results, says: tunnelFailed)
    guard case .failed(let problem)? = stack.workspace.node(stack.id)?.state else {
        Issue.record("expected a failure")
        return
    }
    #expect(problem.title == "Can't find the SSH key file “k”" && problem.details?.contains("/Users/x/.ssh/k") == true)
    #expect(stack.tunnels.requests.isEmpty)
}

@Test(
    "a changed SSH host key reaches agents without the steps to replace it", .spec("MCP-36", "CONN-16"),
    .timeLimit(.minutes(3)))
func changedKeyStaysInBison() async throws {
    var trusting = aliased
    trusting.trustedHostKey = FakeSSHTunnelOpener.key(host: "workbastion", port: 22)
    let stack = try AgentStack(ssh: trusting)
    let changed = LiveSSHTunnels.problem(
        for: .hostKeyMismatch(expected: "SHA256:oldOldOld", actual: SSHHostKey(blob: Data([0, 0, 0, 1, 0x41]))))
    #expect(changed.recoverySuggestion?.contains("Edit Connection") == true)  // what the user reads
    let results = await callEveryConnectingTool(stack) { stack.tunnels.fail(at: .sshHostKey, with: changed) }
    expectNothingLeaks(results, says: tunnelFailed)
}

@Test(
    "agents never get a question about a new SSH key asked: they're told to have the user connect once",
    .spec("CONN-16", "MCP-36"), .timeLimit(.minutes(3)))
func agentsNeverAsk() async throws {
    let stack = try AgentStack()
    let results = await callEveryConnectingTool(stack) {}
    expectNothingLeaks(results, says: keyNotChecked)
    #expect(stack.workspace.hostKeyPrompts.isEmpty)
    #expect(stack.tunnels.requests.count == results.count)  // each tried, none asked
    // In Bison, the connection says how to check the key.
    guard case .failed(let problem)? = stack.workspace.node(stack.id)?.state else {
        Issue.record("expected a failure")
        return
    }
    #expect(problem.message == "Connect to “Prod” from the sidebar to check its SSH server's key.")
}

@Test(
    "a dashboard an agent opens runs its widgets as the agent: no question about a new SSH key",
    .spec("CONN-16", "DSH-07"), .timeLimit(.minutes(3)))
func agentOpenedDashboardNeverAsks() async throws {
    let stack = try AgentStack()
    // Whoever selects it: the window opens the dashboard on their behalf (MainWindow), as the agent's call does.
    ConnectInitiator.$current.withValue(.agent) { stack.workspace.selection = .dashboard("ops") }
    #expect(stack.workspace.selectionInitiator == .agent)
    stack.workspace.selection = .queryBuilder
    #expect(stack.workspace.selectionInitiator == .user)

    let store = InMemoryDashboards()
    let widget = DashboardWidget(
        id: "m", title: "Orders", kind: .metric(MetricSpec()),
        source: DataSource(
            connection: "Prod", database: "shop", collection: "orders", query: "db.orders.countDocuments({})"))
    let dashboard = Dashboard(title: "Ops", widgets: [widget])
    try await store.save(dashboard, id: "ops")
    let model = DashboardModel(
        id: "ops", dashboard: dashboard, workspace: stack.workspace, library: DashboardLibrary(store: store))
    await ConnectInitiator.$current.withValue(.agent) { await model.runAndWait() }
    #expect(stack.workspace.hostKeyPrompts.isEmpty)
    guard case .failed(let problem) = model.state(of: widget) else {
        Issue.record("expected the widget to fail")
        return
    }
    #expect(problem.title == "SSH server key not checked yet")
}

@Test(
    "the Query Builder lists a target an agent chose as the agent: no question about a new SSH key",
    .spec("CONN-16", "QRY-09"), .timeLimit(.minutes(3)))
func agentChosenQueryBuilderTargetNeverAsks() async throws {
    let stack = try AgentStack()
    let builder = QueryBuilderModel(workspace: stack.workspace, store: InMemorySavedQueries())
    ConnectInitiator.$current.withValue(.agent) {
        builder.target = QueryBuilderModel.Target(connectionID: stack.id, database: "shop")
    }
    await builder.loadTargetLists()  // what the view does when the target changes
    #expect(stack.workspace.hostKeyPrompts.isEmpty)
    #expect(stack.workspace.node(stack.id)?.sshFailure == .hostKeyNotChecked)

    // The user's own choice asks.
    builder.connectionChoice = nil
    builder.connectionChoice = stack.id
    let listing = Task { await builder.loadTargetLists() }
    try await waitUntil { stack.workspace.hostKeyPrompt(on: .mainWindow) != nil }
    stack.workspace.withdrawHostKeyQuestions(on: .mainWindow)
    await listing.value
}

// MARK: The app's entry points for agents (CONN-16)

/// A connector that notes whom each connect was for: `ConnectInitiator.current`, which a connect's own task inherits.
private nonisolated final class NotingConnector: DatabaseConnector {
    private let base = ScriptedDatabaseConnector()
    private let noted = Mutex<[ConnectInitiator]>([])

    var initiators: [ConnectInitiator] { noted.withLock { $0 } }

    func connect(to profile: ConnectionProfile) async throws -> any DatabaseClient {
        let initiator = ConnectInitiator.current
        noted.withLock { $0.append(initiator) }
        return try await base.connect(to: profile)
    }
}

/// Whom each call that reached it was for (`ConnectInitiator.current`).
private final class InitiatorLog {
    private(set) var initiators: [ConnectInitiator] = []

    func note() { initiators.append(ConnectInitiator.current) }
}

@Test(
    "the workspace directory is agents' only: whoever calls it, what it does and connects is the agent's",
    .spec("CONN-16"), .timeLimit(.minutes(3)))
func directoryRunsAsTheAgent() async throws {
    let local = ConnectionProfile(name: "Local", uri: "mongodb://localhost", agentLevel: .read)
    let connector = NotingConnector()
    let workspace = WorkspaceModel(connections: [local], connector: connector)
    let log = InitiatorLog()
    var preferences = AgentPreferences()
    preferences.isEnabled = true
    let directory = WorkspaceDirectory(workspace: workspace) {
        log.note()
        return preferences
    }
    #expect(ConnectInitiator.current == .user)  // a plain caller: no MCP call around it

    _ = await directory.connections()
    _ = await directory.settings()
    _ = try await directory.client(for: local.id.uuidString)
    #expect(log.initiators == [.agent, .agent])
    #expect(connector.initiators == [.agent])
}

@Test(
    "the app controller is agents' only: whoever calls it, a dashboard it opens never asks about a new SSH key",
    .spec("CONN-16", "DSH-07"), .timeLimit(.minutes(3)))
func controllerRunsAsTheAgent() async throws {
    let prod = ConnectionProfile(name: "Prod", uri: "mongodb://db.internal:27017", agentLevel: .read, ssh: aliased)
    let local = ConnectionProfile(name: "Local", uri: "mongodb://localhost", agentLevel: .read)
    let workspace = WorkspaceModel(
        connections: [prod, local], connector: ScriptedDatabaseConnector(), fileAccess: FakeConnectionFileAccess(),
        tunnels: FakeSSHTunnelOpener())
    let widget = DashboardWidget(
        id: "m", title: "Orders", kind: .metric(MetricSpec()),
        source: DataSource(
            connection: "Prod", database: "shop", collection: "orders", query: "db.orders.countDocuments({})"))
    let store = HookedDashboards(["ops": Dashboard(title: "Ops", widgets: [widget])])
    let log = InitiatorLog()
    store.onRead { _, _ in log.note() }
    let dashboards = DashboardsModel(workspace: workspace, library: DashboardLibrary(store: store))
    let controller = WorkspaceAppController(driver: WorkspaceAppDriver(workspace: workspace, dashboards: dashboards))
    #expect(ConnectInitiator.current == .user)  // a plain caller: no MCP call around it

    // The policy's lookup, then the open: the agent's, so Prod's new key isn't asked about.
    let checked = try await checkedDashboard("ops", in: controller)
    _ = try await controller.openDashboard(checked, activate: false)
    let model = try #require(dashboards.current)
    try await waitUntil { !model.isRunning || !workspace.hostKeyPrompts.isEmpty }
    #expect(workspace.hostKeyPrompts.isEmpty && workspace.selectionInitiator == .agent)
    workspace.withdrawHostKeyQuestions(on: .mainWindow)  // one asked by mistake would hold the run
    await model.settled()
    guard case .failed(let problem) = model.state(of: widget) else {
        Issue.record("expected the widget to fail")
        return
    }
    #expect(problem.title == "SSH server key not checked yet")
    #expect(!log.initiators.isEmpty && log.initiators.allSatisfy { $0 == .agent })

    // Showing a collection selects it on the agent's behalf.
    _ = try await controller.openCollection(
        local.id.uuidString, namespace: MongoNamespace(database: "shop", collection: "orders"), view: .documents,
        activate: false)
    #expect(workspace.selectionInitiator == .agent)
}

// MARK: Sign-in (MCP-36)

@Test(
    "a refused sign-in never shows agents the connection string's authSource or mechanism",
    .spec("MCP-36", "CONN-05"), .timeLimit(.minutes(3)))
func signInFailureStaysInBison() async throws {
    let connector = ScriptedDatabaseConnector()
    connector.failConnect(
        with: SignInFailure(
            Problem(
                title: "Can't sign in to db.internal", message: "The user is looked up in “payroll”.",
                recoverySuggestion: "The connection string also asks for SCRAM-SHA-1 (authMechanism).",
                details: "Authentication failed.")))
    let stack = try AgentStack(ssh: nil, connector: connector)
    let results = await callEveryConnectingTool(stack) {}
    for (tool, result) in results {
        for leak in ["payroll", "authMechanism", "SCRAM", "Can't sign in"] {
            #expect(!result.contains(leak), "\(tool) leaks \(leak): \(result)")
        }
        if tool != "open_connection" {
            #expect(
                result.contains("Signing in to “Prod” failed. The user can see why in Tallhorn."), "\(tool): \(result)")
        }
    }
    // The user still reads the whole problem.
    guard case .failed(let problem)? = stack.workspace.node(stack.id)?.state else {
        Issue.record("expected a failure")
        return
    }
    #expect(problem.message == "The user is looked up in “payroll”.")
}

// MARK: Connection files (MCP-36)

@Test(
    "a CA file that can't be opened never names its path to agents, only that a file couldn't be opened",
    .spec("MCP-36", "CONN-04"), .timeLimit(.minutes(3)))
func missingCAFileStaysInBison() async throws {
    // Named in the connection string, with no bookmark to open it through, and nothing there.
    let stack = try AgentStack(
        ssh: nil, uri: "mongodb://db.internal:27017/?tls=true&tlsCAFile=%2FUsers%2Fx%2Fcerts%2Fcorp-ca.pem",
        fileAccess: SecurityScopedConnectionFiles())
    var results = await callEveryConnectingTool(stack) {}
    results["count"] = await stack.call("count", ["database": "shop", "collection": "orders", "filter": [:]])
    let sentence =
        "A file the connection “Prod” uses (its CA file or client certificate) can't be opened. The user can see why "
        + "in Tallhorn."
    for (tool, result) in results {
        for leak in ["/Users/x", "corp-ca.pem", "NSCocoaErrorDomain", "CA file “", "Edit Connection"] {
            #expect(!result.contains(leak), "\(tool) leaks \(leak): \(result)")
        }
        if tool == "open_connection" {
            #expect(result.contains("\"connected\":false"), "\(tool): \(result)")
        } else {
            #expect(result.contains(sentence), "\(tool): \(result)")
        }
    }
    // The user still reads which file, and where it was.
    guard case .failed(let problem)? = stack.workspace.node(stack.id)?.state else {
        Issue.record("expected a failure")
        return
    }
    #expect(problem.title == "Can't find the CA file “corp-ca.pem”")
    #expect(problem.details?.hasPrefix("/Users/x/certs/corp-ca.pem") == true)
}
