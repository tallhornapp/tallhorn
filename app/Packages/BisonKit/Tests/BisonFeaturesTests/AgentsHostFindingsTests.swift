import BSONCore
import BisonDomain
import BisonMCP
import BisonTestSupport
import Foundation
import MCPAudit
import MCPPolicy
import SuiteCore
import SuiteKeychain
import SuiteStorage
import SuiteTestSupport
import Synchronization
import Testing

@testable import BisonFeatures

/// Holds every prompt until the test answers it.
private final class HoldingPresenter: ConfirmationPresenter {
    private let waiting = Mutex<[CheckedContinuation<ConfirmationAnswer, Never>]>([])
    var count: Int { waiting.withLock { $0.count } }

    func present(_ request: ConfirmationRequest, principal: Principal) async -> ConfirmationAnswer {
        await withCheckedContinuation { continuation in waiting.withLock { $0.append(continuation) } }
    }

    func answerAll(_ answer: ConfirmationAnswer) {
        waiting.withLock { list in
            list.forEach { $0.resume(returning: answer) }
            list.removeAll()
        }
    }
}

private func runningHost(presenter: any ConfirmationPresenter) async throws -> (AgentsHost, URL, UUID) {
    let writer = ConnectionProfile(name: "Writer", uri: "mongodb://h", agentLevel: .readWrite)
    let workspace = WorkspaceModel(connections: [writer], connector: ScriptedDatabaseConnector())
    let defaults = try #require(UserDefaults(suiteName: "agents-findings-\(UUID().uuidString)"))
    let store = AuditStore(database: try AppDatabase.inMemory(migrations: AuditStore.migrations))
    // A frozen policy clock: under a full parallel run each call can wait a minute for the main actor, and on the
    // real clock the denials then fell outside the lockout's 60 s window, so the pause never came.
    let host = AgentsHost(
        workspace: workspace, auditStore: store, keychain: InMemoryKeychainClient(), defaults: defaults,
        presenter: presenter, clock: TestClock(), now: { Date() })
    host.preferences.isEnabled = true
    await host.apply()
    return (host, try #require(host.serverURL), writer.id)
}

/// One stateless (2026-07-28) tools/call.
@discardableResult
private func call(_ url: URL, token: String, _ tool: String, _ arguments: [String: Any]) async throws -> String {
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
    let body: [String: Any] = [
        "jsonrpc": "2.0", "id": 1, "method": "tools/call",
        "params": ["name": tool, "arguments": arguments, "_meta": meta],
    ]
    request.httpBody = try JSONSerialization.data(withJSONObject: body)
    let (data, _) = try await URLSession.shared.data(for: request)
    return String(decoding: data, as: UTF8.self)
}

@Test(
    "repeated refused requests pause the client, the app says so, and the user can lift it", .spec("MCP-24"),
    .timeLimit(.minutes(3)))
func pausedClientBanner() async throws {
    let (host, url, _) = try await runningHost(presenter: DenyAllPresenter())
    #expect(host.pausedClient == nil)
    for _ in 0..<6 {
        try await call(url, token: host.token, "find", ["connection": "nope", "database": "d", "collection": "c"])
    }
    try await waitUntil { host.pausedClient != nil }
    // Self-reported, so marked unverified (any client with the token could use that name).
    #expect(host.pausedClient?.clientName == "Test Agent 1 (unverified)")
    let paused = try await call(url, token: host.token, "list_connections", [:])
    #expect(paused.contains("limit_exceeded"))

    host.resumePausedClient()
    #expect(host.pausedClient == nil)
    let resumed = try await call(url, token: host.token, "list_connections", [:])
    #expect(!resumed.contains("limit_exceeded"))

    host.preferences.isEnabled = false
    await host.apply()
}

@Test("requests waiting for approval are listed until answered", .spec("MCP-42", "UI-07"), .timeLimit(.minutes(3)))
func pendingApprovalsAreListed() async throws {
    let presenter = HoldingPresenter()
    let (host, url, writer) = try await runningHost(presenter: presenter)
    var reported: [Int] = []  // what the approval card hears
    host.onPendingApprovalsChange = { reported.append($0.count) }
    let token = host.token
    let write = Task {
        try await call(
            url, token: token, "insert_documents",
            ["connection": writer.uuidString, "database": "shop", "collection": "users", "documents": [["a": 1]]])
    }
    try await waitWhile { host.pendingApprovals.isEmpty }
    #expect(reported.last == 1)
    // Self-reported, so marked like everywhere else it's shown.
    #expect(host.pendingApprovals.first?.clientName == "Test Agent 1 (unverified)")
    #expect(host.pendingApprovals.first?.title.hasPrefix("Allow Test Agent to insert") == true)

    try await waitWhile { presenter.count == 0 }
    presenter.answerAll(.deny)
    _ = try await write.value
    try await waitWhile { !host.pendingApprovals.isEmpty }
    #expect(reported.last == 0)

    host.preferences.isEnabled = false
    await host.apply()
    #expect(host.pendingApprovals.isEmpty && host.pausedClient == nil)
}

@Test("removing a default redaction pattern is flagged and can be undone", .spec("MCP-03"))
func removedDefaultPatterns() {
    var preferences = AgentPreferences()
    #expect(preferences.removedDefaultPatterns.isEmpty)
    preferences.redactionPatterns = ["email", "*password*"]
    #expect(preferences.removedDefaultPatterns.first == "*passwd*")
    #expect(preferences.removedDefaultPatterns.count == Redactor.commonSecretPatterns.count - 1)
    preferences.restoreDefaultPatterns()
    #expect(preferences.removedDefaultPatterns.isEmpty)
    #expect(preferences.redactionPatterns.first == "email")
}

@Test("an edit that drops default redaction patterns is caught before it applies", .spec("MCP-03"))
func droppedDefaultPatterns() {
    // QA F-M13-1: one keystroke replaced the whole list, and agents saw passwordHash and apiToken at once.
    var preferences = AgentPreferences()
    let all = preferences.redactionPatterns
    #expect(preferences.defaultPatternsDropped(by: all + ["pin"]).isEmpty)  // adding is fine
    #expect(preferences.defaultPatternsDropped(by: ["pin"]) == Redactor.commonSecretPatterns)  // a wiped list
    // Case doesn't matter, as in redaction.
    #expect(preferences.defaultPatternsDropped(by: all.map { $0.uppercased() }).isEmpty)
    // A default already removed (and confirmed) isn't asked about again.
    preferences.redactionPatterns = Array(all.dropFirst())
    #expect(preferences.defaultPatternsDropped(by: Array(all.dropFirst())).isEmpty)
    #expect(preferences.defaultPatternsDropped(by: Array(all.dropFirst(2))) == [all[1]])
}

@Test("Agent Activity filters by client text, connection and period, and names connections", .spec("MCP-41"))
func auditLogFilters() async throws {
    let store = AuditStore(database: try AppDatabase.inMemory(migrations: AuditStore.migrations))
    let connection = UUID()
    let now = Date()
    func record(_ client: String, connection: String?, at date: Date) -> AuditRecord {
        AuditRecord(
            timestamp: date, clientName: client, clientVersion: nil, verifiedIdentity: nil, transport: "http",
            connectionID: connection, namespace: nil, method: "tools/call", tool: "find", arguments: nil,
            decision: .allowed, itemCount: nil, durationMilliseconds: 1, errorCode: nil)
    }
    try await store.append(record("Claude Code", connection: connection.uuidString, at: now))
    try await store.append(record("Cursor", connection: nil, at: now.addingTimeInterval(-2 * 3600)))
    try await store.append(record("Claude Desktop", connection: nil, at: now.addingTimeInterval(-3 * 86_400)))
    let model = AuditLogModel(store: store, connectionNames: { [(connection, "Local")] }, now: { now })

    model.clientFilter = "claude"
    await model.reload()
    #expect(model.records.value?.count == 2)
    model.clientFilter = ""
    model.period = .lastHour
    await model.reload()
    #expect(model.records.value?.map(\.clientName) == ["Claude Code"])
    model.period = .lastWeek
    model.connectionFilter = connection
    await model.reload()
    #expect(model.records.value?.count == 1)
    #expect(model.connectionName(connection.uuidString) == "Local")
    // An id that isn't one of the user's connections is what the agent sent: marked, never passed off as a name.
    #expect(model.connectionName(nil) == "—" && model.connectionName("gone") == "gone (unverified)")
    #expect(AuditLogModel.Period.allCases.map(\.title).count == 5)
}

@Test("a connection's agent databases are edited, saved and loaded back", .spec("MCP-02"))
func agentDatabasesRoundTrip() throws {
    let editor = ConnectionEditorModel(uri: try MongoURI(parsing: "mongodb://h"))
    editor.agentLevel = .read
    #expect(editor.agentDatabases == nil)
    editor.limitsAgentDatabases = true
    editor.agentDatabasesText = "sales\n analytics , sales,\n\n"
    #expect(editor.agentDatabases == ["sales", "analytics"])

    let database = try AppDatabase.inMemory(migrations: StoredConnectionRepository.migrations)
    let repository = StoredConnectionRepository(database: database, keychain: InMemoryKeychainClient())
    var profile = ConnectionProfile(name: "Listed", uri: "mongodb://h", agentLevel: .read)
    profile.agentDatabases = ["sales", "analytics"]
    try repository.save(profile, password: .keep)
    let open = ConnectionProfile(name: "Open", uri: "mongodb://h", agentLevel: .read)
    try repository.save(open, password: .keep)
    let loaded = try repository.loadAll()
    #expect(loaded.first { $0.id == profile.id }?.agentDatabases == ["sales", "analytics"])
    #expect(loaded.first { $0.id == open.id }?.agentDatabases == nil)

    let edited = ConnectionEditorModel(editing: profile, password: nil)
    #expect(edited.limitsAgentDatabases && edited.agentDatabasesText == "sales\nanalytics")
}

// MARK: - Batch findings: pending approvals, the pause banner, grants, the audit log, preferences

/// Answers every prompt the same way and counts them.
private final class AnsweringPresenter: ConfirmationPresenter {
    private let prompts = Mutex<[ConfirmationRequest]>([])
    let answer: ConfirmationAnswer
    init(_ answer: ConfirmationAnswer) { self.answer = answer }
    var count: Int { prompts.withLock { $0.count } }

    func present(_ request: ConfirmationRequest, principal: Principal) async -> ConfirmationAnswer {
        prompts.withLock { $0.append(request) }
        return answer
    }
}

private func host(
    _ profiles: [ConnectionProfile], presenter: any ConfirmationPresenter, store: AuditStore? = nil,
    clock: TestClock = TestClock(), now: Date = Date(timeIntervalSince1970: 1_800_000_000)
) async throws -> AgentsHost {
    let workspace = WorkspaceModel(connections: profiles, connector: ScriptedDatabaseConnector())
    let defaults = try #require(UserDefaults(suiteName: "agents-batch-\(UUID().uuidString)"))
    let host = AgentsHost(
        workspace: workspace,
        auditStore: try store ?? AuditStore(database: AppDatabase.inMemory(migrations: AuditStore.migrations)),
        keychain: InMemoryKeychainClient(), defaults: defaults, presenter: presenter, clock: clock, now: { now })
    host.preferences.isEnabled = true
    await host.apply()
    return host
}

@Test(
    "every request waiting for approval is counted, queued ones too", .spec("MCP-42", "UI-07"),
    .timeLimit(.minutes(3)))
func queuedApprovalsAreCounted() async throws {
    let presenter = HoldingPresenter()
    let writer = ConnectionProfile(name: "Writer", uri: "mongodb://h", agentLevel: .readWrite)
    let agents = try await host([writer], presenter: presenter)
    let url = try #require(agents.serverURL)
    let token = agents.token
    let insert: [String: Any] = [
        "connection": writer.id.uuidString, "database": "shop", "collection": "users", "documents": [["a": 1]],
    ]
    // Writes never share a prompt: one shows, the other waits behind it.
    let first = Task { try await call(url, token: token, "insert_documents", insert) }
    let second = Task { try await call(url, token: token, "insert_documents", insert) }
    try await waitWhile { agents.pendingApprovals.count < 2 }
    #expect(agents.pendingApprovals.allSatisfy { $0.clientName == "Test Agent 1 (unverified)" })
    try await waitWhile { presenter.count < 1 }
    presenter.answerAll(.deny)
    try await waitWhile { presenter.count < 1 }
    presenter.answerAll(.deny)
    _ = try await first.value
    _ = try await second.value
    try await waitWhile { !agents.pendingApprovals.isEmpty }
    agents.preferences.isEnabled = false
    await agents.apply()
}

@Test(
    "the pause banner shows the lockout's real end and goes when the lockout does", .spec("MCP-24"),
    .timeLimit(.minutes(3)))
func pauseBannerFollowsTheLockout() async throws {
    let clock = TestClock()
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let agents = try await host([], presenter: DenyAllPresenter(), clock: clock, now: now)
    let url = try #require(agents.serverURL)
    for _ in 0..<6 {
        try await call(url, token: agents.token, "find", ["connection": "nope", "database": "d", "collection": "c"])
    }
    try await waitUntil { agents.pausedClient != nil }
    #expect(agents.pausedClient?.until == now.addingTimeInterval(300))
    // The lockout ends on the policy's clock; the banner goes with it.
    await clock.waitForSleepers()
    clock.advance(by: .seconds(300))
    try await waitUntil { agents.pausedClient == nil }
    let resumed = try await call(url, token: agents.token, "list_connections", [:])
    #expect(!resumed.contains("limit_exceeded"))
    agents.preferences.isEnabled = false
    await agents.apply()
}

@Test("a new token ends the approvals clients were given with the old one", .spec("MCP-37", "MCP-13"))
func regeneratingEndsGrants() async throws {
    let presenter = AnsweringPresenter(.allowFor(.seconds(900)))
    let production = ConnectionProfile(
        name: "Prod", uri: "mongodb://h", environment: .production, agentLevel: .showInApp)
    let agents = try await host([production], presenter: presenter)
    let url = try #require(agents.serverURL)
    let show: [String: Any] = [
        "connection": production.id.uuidString, "database": "shop", "collection": "users", "find": [:],
        "activate": false,
    ]
    try await call(url, token: agents.token, "show_query", show)
    try await call(url, token: agents.token, "show_query", show)
    #expect(presenter.count == 1)
    agents.regenerateToken()
    try await call(url, token: agents.token, "show_query", show)
    #expect(presenter.count == 2)
    agents.preferences.isEnabled = false
    await agents.apply()
}

@Test(
    "a request the activity log couldn't store is counted, so Settings can say the log is incomplete", .spec("MCP-40"),
    .timeLimit(.minutes(3)))
func droppedAuditRecordsAreCounted() async throws {
    // A database without the audit table: every append fails.
    let broken = AuditStore(database: try AppDatabase.inMemory(migrations: []))
    let agents = try await host([], presenter: DenyAllPresenter(), store: broken)
    let url = try #require(agents.serverURL)
    #expect(agents.droppedAuditRecords == 0)
    try await call(url, token: agents.token, "list_connections", [:])
    try await waitWhile { agents.droppedAuditRecords == 0 }
    #expect(agents.droppedAuditRecords == 1)
    agents.preferences.isEnabled = false
    await agents.apply()
}

@Test("Agent Activity hears about new calls while it's open", .spec("MCP-41"), .timeLimit(.minutes(3)))
func activityRefreshesOnNewCalls() async throws {
    let agents = try await host([], presenter: DenyAllPresenter())
    let log = try #require(agents.auditLog)
    // The window follows new calls while it's open.
    let following = Task { await log.followNewRecords() }
    try await waitWhile { !log.isFollowingNewRecords }
    try await call(try #require(agents.serverURL), token: agents.token, "list_connections", [:])
    try await waitWhile { log.records.value?.count != 1 }
    following.cancel()
    await following.value
    #expect(!log.isFollowingNewRecords)
    agents.preferences.isEnabled = false
    await agents.apply()
}

@Test(
    "a flood of agent calls refreshes Agent Activity at a steady pace instead of postponing it", .spec("MCP-41"),
    .timeLimit(.minutes(3)))
func activityRefreshIsThrottled() async throws {
    let store = AuditStore(database: try AppDatabase.inMemory(migrations: AuditStore.migrations))
    let clock = TestClock()
    let log = AuditLogModel(store: store, clock: clock)
    func append(_ count: Int) async throws {
        for _ in 0..<count {
            try await store.append(
                AuditRecord(
                    timestamp: Date(timeIntervalSince1970: 1_800_000_000), clientName: "Flood", transport: "http",
                    method: "tools/call", tool: "find", decision: .allowed))
            log.recordsDidChange()
        }
    }
    let replaced = Task { await log.followNewRecords() }
    while !log.isFollowingNewRecords { await Task.yield() }
    // A window opened again takes over: the one before stops following.
    let following = Task { await log.followNewRecords() }
    await replaced.value
    #expect(log.isFollowingNewRecords)
    // The first call after a quiet spell shows at once.
    try await append(1)
    while log.records.value?.count != 1 { await Task.yield() }
    // More keep coming: one reload per interval, not one per call, and none postponed by the next call.
    await clock.waitForSleepers()
    try await append(50)
    #expect(log.records.value?.count == 1)
    clock.advance(by: AuditLogModel.refreshInterval)
    while log.records.value?.count != 51 { await Task.yield() }
    // Closing the window ends it, mid-pause too.
    following.cancel()
    await following.value
    #expect(!log.isFollowingNewRecords)
}

@Test(
    "dismissing the pause banner stops following the pause, which still runs its course", .spec("MCP-24"),
    .timeLimit(.minutes(3)))
func dismissedPauseStaysDismissed() async throws {
    let clock = TestClock()
    let agents = try await host([], presenter: DenyAllPresenter(), clock: clock)
    let url = try #require(agents.serverURL)
    for _ in 0..<6 {
        try await call(url, token: agents.token, "find", ["connection": "nope", "database": "d", "collection": "c"])
    }
    try await waitUntil { agents.pausedClient != nil }
    await clock.waitForSleepers()
    agents.dismissPausedClient()
    #expect(agents.pausedClient == nil)
    // The banner's watch ends with it: nothing sleeps on the pause any more, so it can't bring the banner back.
    try await waitWhile { clock.pendingSleepCount > 0 }
    #expect(try await call(url, token: agents.token, "list_connections", [:]).contains("limit_exceeded"))
    #expect(agents.pausedClient == nil)
    agents.preferences.isEnabled = false
    await agents.apply()
}

@Test("a client is named in the user's language, and marked unless a transport verified it", .spec("MCP-24", "MCP-42"))
func clientLabels() {
    let unverified = Principal(clientName: "Claude Code", clientVersion: "2.1", transport: "http", credentialID: "t")
    #expect(AgentsHost.clientLabel(unverified) == "Claude Code 2.1 (unverified)")
    var verified = unverified
    verified.verifiedIdentity = "TEAMID.com.example.agent"
    #expect(AgentsHost.clientLabel(verified) == "Claude Code 2.1")
}

@Test("a cancelled reload leaves the rows on screen", .spec("MCP-41"))
func cancelledReloadKeepsRows() async throws {
    let store = AuditStore(database: try AppDatabase.inMemory(migrations: AuditStore.migrations))
    try await store.append(
        AuditRecord(
            timestamp: Date(timeIntervalSince1970: 1_800_000_000), clientName: "Claude Code", transport: "http",
            method: "tools/call", tool: "find", decision: .allowed))
    let model = AuditLogModel(store: store)
    await model.reload()
    #expect(model.records.value?.count == 1)
    let cancelled = Task { await model.reload() }
    cancelled.cancel()
    await cancelled.value
    #expect(model.records.value?.count == 1)
    // A first load that's cancelled leaves an idle list for the next one, not a spinner.
    let fresh = AuditLogModel(store: store)
    let first = Task { await fresh.reload() }
    first.cancel()
    await first.value
    #expect(fresh.records.value == nil && fresh.records.isLoading == false)
}

@Test("settings saved by another build keep every key they have", .spec("MCP-03", "MCP-20"))
func preferencesDecodeKeyByKey() throws {
    let defaults = try #require(UserDefaults(suiteName: "agents-prefs-\(UUID().uuidString)"))
    // No maxDocumentsPerCall, bringToFront or shareSelectedDocuments, and a confirmation this build doesn't know.
    let stored = #"{"isEnabled":true,"port":4100,"redactionPatterns":["*secret*","email"],"confirmation":"sometimes"}"#
    defaults.set(Data(stored.utf8), forKey: AgentPreferences.defaultsKey)
    let loaded = AgentPreferences.load(from: defaults)
    #expect(loaded.redactionPatterns == ["*secret*", "email"])
    #expect(loaded.isEnabled && loaded.port == 4100)
    #expect(loaded.confirmation == .always && loaded.maxDocumentsPerCall == 50 && loaded.bringToFront)
    // Whatever isn't JSON at all still falls back to the defaults.
    defaults.set(Data("nope".utf8), forKey: AgentPreferences.defaultsKey)
    #expect(AgentPreferences.load(from: defaults) == AgentPreferences())
}

@Test("removing a default pattern is flagged only when no pattern covers it, in any case", .spec("MCP-03"))
func removedDefaultsIgnoreCase() {
    var preferences = AgentPreferences()
    preferences.redactionPatterns = Redactor.commonSecretPatterns.map { $0.uppercased() }
    #expect(preferences.removedDefaultPatterns.isEmpty)
    preferences.redactionPatterns.removeFirst()
    #expect(preferences.removedDefaultPatterns == ["*password*"])
}
