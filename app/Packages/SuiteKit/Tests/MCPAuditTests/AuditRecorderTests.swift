import Foundation
import MCPAudit
import MCPCore
import MCPPolicy
import MCPWire
import SuiteStorage
import SuiteTestSupport
import Synchronization
import Testing

private func request(
    outcome: RequestOutcome, verdict: PolicyVerdict? = nil, arguments: JSONValue? = nil
) -> RequestRecord {
    let annotations = RequestAnnotations()
    annotations[PolicyVerdictKey.self] = verdict
    annotations[ResourceAnnotationKey.self] = ResourceAnnotation(connectionID: "c1", namespace: "shop.orders")
    annotations[ItemCountAnnotationKey.self] = 7
    return RequestRecord(
        requestID: .int(1), method: "tools/call", toolName: "find", arguments: arguments,
        protocolVersion: .november2025, client: ClientInfo(name: "Claude Code", version: "2.1"),
        connection: ConnectionContext(transport: "http", credentialID: "t"),
        startedAt: Date(timeIntervalSince1970: 100), duration: .milliseconds(1500), outcome: outcome,
        annotations: annotations)
}

@Test(
    "outcomes and verdicts map to one audit decision", .spec("MCP-40"),
    arguments: [
        (RequestOutcome.succeeded, nil, AuditDecision.allowed, nil),
        (.succeeded, .confirmed, .confirmed, nil),
        (.toolError(.denied), .deniedByPolicy, .deniedByPolicy, "denied"),
        (.toolError(.userRejected), .rejectedByUser, .rejectedByUser, "user_rejected"),
        (.toolError(.timeout), .timeout, .timeout, "timeout"),
        (.toolError(.notFound), .allowed, .error, "not_found"),
        (.toolError(.invalidArgument), nil, .error, "invalid_argument"),
        (.protocolError(-32602), nil, .error, "jsonrpc-32602"),
        (.cancelled, .confirmed, .cancelled, "cancelled"),
        (.cancelled, nil, .cancelled, "cancelled"),
        (.cancelled, .rejectedByUser, .rejectedByUser, "cancelled"),
        // Abandoned while the approval panel was up (LC4): cancelled, never put down to the user.
        (.cancelled, .cancelled, .cancelled, "cancelled"),
        (.toolError(.cancelled), .cancelled, .cancelled, "cancelled"),
        (.toolError(.cancelled), nil, .cancelled, "cancelled"),
    ] as [(RequestOutcome, PolicyVerdict?, AuditDecision, String?)])
func decisionMapping(outcome: RequestOutcome, verdict: PolicyVerdict?, decision: AuditDecision, code: String?) throws {
    let recorder = AuditRecorder(
        store: AuditStore(database: try AppDatabase.inMemory(migrations: AuditStore.migrations)))
    let record = recorder.makeRecord(request(outcome: outcome, verdict: verdict))
    #expect(record.decision == decision)
    #expect(record.errorCode == code)
}

@Test("records carry client, resource, count and duration but redacted, body-free arguments", .spec("MCP-40"))
func recordContents() throws {
    let recorder = AuditRecorder(
        store: AuditStore(database: try AppDatabase.inMemory(migrations: AuditStore.migrations)),
        omittedArgumentKeys: ["documents", "update", "replacement"])
    let annotated = request(
        outcome: .succeeded,
        arguments: [
            "filter": ["password": "hunter2", "ssn_hint": "x"], "documents": [["a": 1], ["b": 2]],
            "update": ["$set": ["x": 1]], "replacement": "r", "limit": 5,
        ])
    annotated.annotations[RedactorKey.self] = Redactor(patterns: ["ssn*"])
    let record = recorder.makeRecord(annotated)
    #expect(record.clientName == "Claude Code" && record.clientVersion == "2.1")
    #expect(record.verifiedIdentity == nil && record.transport == "http")
    #expect(record.connectionID == "c1" && record.namespace == "shop.orders")
    #expect(record.itemCount == 7 && record.durationMilliseconds == 1500)
    #expect(record.timestamp == Date(timeIntervalSince1970: 100))
    let arguments = try #require(record.arguments)
    #expect(!arguments.contains("hunter2") && arguments.contains("[redacted]"))
    #expect(arguments.contains(#""ssn_hint":"[redacted]""#))
    #expect(arguments.contains("[omitted: 2 items]") && arguments.contains("[omitted: 1 fields]"))
    #expect(arguments.contains(#""replacement":"[omitted]""#))
    #expect(!arguments.contains(#""a":1"#))

    let bare = recorder.makeRecord(
        RequestRecord(
            requestID: .int(2), method: "tools/list", connection: ConnectionContext(transport: "http"),
            startedAt: Date()))
    #expect(bare.clientName == Principal.unknownClientName && bare.arguments == nil && bare.tool == nil)
    #expect(recorder.makeRecord(request(outcome: .succeeded, arguments: [1, 2])).arguments == "[1,2]")
}

@Test("the recorder stores exactly one record per request the engine handles", .spec("MCP-40"))
func oneRecordPerRequest() async throws {
    let store = AuditStore(database: try AppDatabase.inMemory(migrations: AuditStore.migrations))
    let appended = Mutex<[AuditRecord]>([])
    let recorder = AuditRecorder(store: store) { record in appended.withLock { $0.append(record) } }
    let registry = ToolRegistry()
    try registry.register(
        ClosureTool(ToolDefinition(name: "find", description: "d", inputSchema: .object(["token": .string()]))) {
            _, context in
            context.annotations[ItemCountAnnotationKey.self] = 2
            return .text("ok")
        })
    let server = MCPServer(
        configuration: ServerConfiguration(name: "s", version: "1"), registry: registry, observer: recorder)
    let meta: JSONValue = [
        MCPMeta.protocolVersionKey: "2026-07-28", MCPMeta.clientCapabilitiesKey: [:],
        MCPMeta.clientInfoKey: ["name": "Codex"],
    ]
    let connection = ConnectionContext(transport: "http", credentialID: "t")
    _ = await server.handle(
        .request(id: .int(1), method: "tools/list", params: ["_meta": meta]), connection: connection)
    _ = await server.handle(
        .request(
            id: .int(2), method: "tools/call",
            params: ["name": "find", "arguments": ["token": "s3cr3t"], "_meta": meta]),
        connection: connection)
    _ = await server.handle(.request(id: .int(3), method: "nope", params: ["_meta": meta]), connection: connection)
    _ = await server.handle(.notification(method: "notifications/initialized", params: nil), connection: connection)

    let records = try await store.records()
    #expect(records.count == 3)
    #expect(appended.withLock { $0.count } == 3)
    let call = try #require(records.first { $0.tool == "find" })
    #expect(call.clientName == "Codex" && call.itemCount == 2 && call.decision == .allowed)
    #expect(call.arguments == #"{"token":"[redacted]"}"#)
    #expect(records.first { $0.method == "nope" }?.errorCode == "jsonrpc-32601")
}

@Test("a failing store doesn't break the request")
func appendFailureIsLogged() async throws {
    let database = try AppDatabase.inMemory(migrations: [])
    let recorder = AuditRecorder(store: AuditStore(database: database))
    await recorder.requestCompleted(request(outcome: .succeeded))
    #expect(
        try database.read { db in
            try Bool.fetchOne(db, sql: "SELECT 1 FROM sqlite_master WHERE name = 'mcp_audit_event'")
        } == nil)
}

@Test("a request the client abandoned is still recorded, even from a cancelled task", .spec("MCP-40", "MCP-22"))
func cancelledRequestIsRecorded() async throws {
    let store = AuditStore(database: try AppDatabase.inMemory(migrations: AuditStore.migrations))
    let recorder = AuditRecorder(store: store)
    let task = Task {
        // The client disconnected while the approval panel was up: the request's task is cancelled.
        withUnsafeCurrentTask { $0?.cancel() }
        await recorder.requestCompleted(request(outcome: .cancelled, verdict: .confirmed))
    }
    await task.value
    let records = try await store.records(matching: AuditQuery())
    #expect(records.count == 1)
    #expect(records.first?.decision == .cancelled && records.first?.errorCode == "cancelled")
}

@Test(
    "a call cancelled after a change started is recorded as interrupted, apart from one cancelled before it ran",
    .spec("MCP-40"))
func interruptedChanges() throws {
    let recorder = AuditRecorder(
        store: AuditStore(database: try AppDatabase.inMemory(migrations: AuditStore.migrations)))
    let started = request(outcome: .cancelled, verdict: .confirmed)
    started.annotations[ChangeStartedKey.self] = true
    #expect(recorder.makeRecord(started).decision == .interrupted)
    let stopped = request(outcome: .toolError(.cancelled), verdict: .allowed)
    stopped.annotations[ChangeStartedKey.self] = true
    #expect(recorder.makeRecord(stopped).decision == .interrupted)
    // Cancelled while the user was being asked: nothing ran.
    #expect(recorder.makeRecord(request(outcome: .cancelled, verdict: .cancelled)).decision == .cancelled)
    // A change that finished despite the cancel is what happened.
    let finished = request(outcome: .succeeded, verdict: .confirmed)
    finished.annotations[ChangeStartedKey.self] = true
    #expect(recorder.makeRecord(finished).decision == .confirmed)
    // A request the transport refused names its status.
    let refused = recorder.makeRecord(request(outcome: .transportRefused(405)))
    #expect(refused.decision == .error && refused.errorCode == "http405")
}

@Test("a refused call's arguments are redacted with the app's own patterns too", .spec("MCP-40", "MCP-03"))
func refusedCallsUseTheUsersPatterns() async throws {
    let store = AuditStore(database: try AppDatabase.inMemory(migrations: AuditStore.migrations))
    let recorder = AuditRecorder(store: store, currentRedactor: { Redactor(patterns: ["email"]) })
    // Denied by policy: no redactor of the call's own, only the app's rules.
    await recorder.requestCompleted(
        request(
            outcome: .toolError(.denied), verdict: .deniedByPolicy,
            arguments: ["filter": ["email": "ann@example.com", "password": "hunter2", "plan": "pro"]]))
    let arguments = try #require(try await store.records().first?.arguments)
    #expect(!arguments.contains("ann@example.com") && !arguments.contains("hunter2"))
    #expect(arguments.contains(#""plan":"pro""#))
}

@Test(
    "text in a call's arguments loses the key: value pairs the redactor hides in data, and the app's redaction runs",
    .spec("MCP-40", "MCP-03"))
func argumentTextIsScrubbed() async throws {
    let store = AuditStore(database: try AppDatabase.inMemory(migrations: AuditStore.migrations))
    let recorder = AuditRecorder(
        store: store, currentRedactor: { Redactor(patterns: ["email"]) },
        redactArguments: { arguments, redactor in
            guard redactor.redacts(field: "email"), case .object(var object) = arguments else { return arguments }
            object["values"] = ["hidden by the app"]
            return .object(object)
        })
    let text = #"db.users.find({ password: 'hunter2', "email": "ann@example.com", plan: 'pro' })"#
    await recorder.requestCompleted(
        request(outcome: .succeeded, verdict: .allowed, arguments: ["text": .string(text), "values": ["555"]]))
    let arguments = try #require(try await store.records().first?.arguments)
    #expect(!arguments.contains("hunter2") && !arguments.contains("ann@example.com"), "\(arguments)")
    #expect(arguments.contains("plan: 'pro'") && arguments.contains("hidden by the app"), "\(arguments)")
    #expect(!arguments.contains("555"), "\(arguments)")
}

@Test(
    "a megabyte of argument text is recorded as quickly as a short one, cut to what the log keeps",
    .spec("MCP-40"), .timeLimit(.minutes(1)))
func longArgumentsAreCheap() throws {
    let recorder = AuditRecorder(
        store: AuditStore(database: try AppDatabase.inMemory(migrations: AuditStore.migrations)))
    let huge = String(repeating: "a", count: 1 << 20)
    let clock = ContinuousClock()
    var record: AuditRecord?
    let elapsed = clock.measure {
        record = recorder.makeRecord(
            request(outcome: .succeeded, arguments: ["filter": ["k": .string(huge)], "text": .string(huge)]),
            rules: Redactor(patterns: ["email"]))
    }
    #expect(elapsed < .seconds(5), "\(elapsed)")
    #expect((record?.arguments?.utf8.count ?? .max) <= AuditStore.argumentLimit)
}

@Test("the app's current rules are fetched only for a request that has arguments")
func rulesOnlyForArguments() async throws {
    let store = AuditStore(database: try AppDatabase.inMemory(migrations: AuditStore.migrations))
    let fetched = Mutex(0)
    let recorder = AuditRecorder(
        store: store,
        currentRedactor: {
            fetched.withLock { $0 += 1 }
            return Redactor(patterns: ["email"])
        })
    await recorder.requestCompleted(request(outcome: .succeeded))
    #expect(fetched.withLock { $0 } == 0)
    await recorder.requestCompleted(request(outcome: .succeeded, arguments: ["email": "ann@example.com"]))
    #expect(fetched.withLock { $0 } == 1)
    #expect(try await store.records().allSatisfy { !($0.arguments ?? "").contains("ann@example.com") })
}
