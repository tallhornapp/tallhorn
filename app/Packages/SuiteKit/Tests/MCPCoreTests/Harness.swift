import Foundation
import MCPCore
import MCPWire
import SuiteTestSupport
import Synchronization

/// Collects messages a request emits (progress, list_changed…).
final class Emitted: Sendable {
    private let messages = Mutex<[JSONRPCMessage]>([])

    var all: [JSONRPCMessage] { messages.withLock { $0 } }

    var emit: @Sendable (JSONRPCMessage) async -> Void {
        { message in self.messages.withLock { $0.append(message) } }
    }

    func waitFor(count: Int) async {
        while messages.withLock({ $0.count }) < count { await Task.yield() }
    }
}

/// Collects request records.
final class RecordingObserver: RequestObserver {
    private let records = Mutex<[RequestRecord]>([])

    var all: [RequestRecord] { records.withLock { $0 } }

    func requestCompleted(_ record: RequestRecord) async {
        records.withLock { $0.append(record) }
    }
}

/// A test server with a few tools:
/// - `echo` returns its arguments as structured content.
/// - `fail` throws `not_found`.
/// - `wait` (read-only) sleeps an hour on the test clock (so it only ends by cancellation).
/// - `progress` reports progress 1, 1 (dropped), 2 and returns.
/// - `typed` has an output schema and fails without structured content.
struct Harness {
    let clock = TestClock()
    let registry = ToolRegistry()
    let observer = RecordingObserver()
    let server: MCPServer
    static let http = ConnectionContext(transport: "http", credentialID: "token-1")

    init(
        interceptor: (any ToolCallInterceptor)? = nil,
        configuration: ServerConfiguration = ServerConfiguration(
            name: "suite-test", version: "1.0", title: "Suite Test", instructions: "Use echo.")
    ) throws {
        server = MCPServer(
            configuration: configuration, registry: registry, interceptor: interceptor, observer: observer,
            clock: clock, now: { Date(timeIntervalSince1970: 1_000) })
        let clock = self.clock
        try registry.register([
            ClosureTool(
                ToolDefinition(
                    name: "echo", title: "Echo", description: "Returns its arguments.",
                    inputSchema: .object(
                        ["text": .string(), "count": .integer(minimum: 0, maximum: 10)], required: ["text"]),
                    annotations: .readOnly, meta: ["anthropic/maxResultSizeChars": 200_000])
            ) { arguments, _ in .structured(.object(arguments)) },
            ClosureTool(ToolDefinition(name: "fail", description: "Always fails.")) { _, _ throws(ToolFailure) in
                throw ToolFailure(.notFound, "No such thing")
            },
            ClosureTool(ToolDefinition(name: "wait", description: "Waits until cancelled.", annotations: .readOnly)) {
                _, _ throws(ToolFailure) in
                try? await clock.sleep(for: .seconds(3600))
                if Task.isCancelled { throw ToolFailure(.cancelled, "cancelled") }
                return .text("done")
            },
            ClosureTool(ToolDefinition(name: "progress", description: "Reports progress.")) { _, context in
                await context.progress.report(1, total: 2, message: "half")
                await context.progress.report(1)
                await context.progress.report(2, total: 2)
                return .text("ok")
            },
            ClosureTool(
                ToolDefinition(
                    name: "typed", description: "Has an output schema.",
                    outputSchema: .object(["error": .any()], additionalProperties: true))
            ) { _, _ throws(ToolFailure) in throw ToolFailure(.timeout, "Too slow") },
        ])
    }

    func request(
        _ id: Int64, _ method: String, _ params: JSONValue? = nil, connection: ConnectionContext = Harness.http,
        emitted: Emitted = Emitted()
    ) async -> MCPReply {
        await server.handle(
            .request(id: .int(id), method: method, params: params), connection: connection, emit: emitted.emit)
    }

    func notify(_ method: String, _ params: JSONValue? = nil, connection: ConnectionContext = Harness.http) async {
        let reply = await server.handle(.notification(method: method, params: params), connection: connection)
        precondition(reply == MCPReply())
    }
}

/// `_meta` for a stateless request.
func statelessMeta(
    version: String = "2026-07-28", client: JSONValue = ["name": "agent", "version": "2.0"],
    extra: [String: JSONValue] = [:]
) -> JSONValue {
    var meta: [String: JSONValue] = [
        MCPMeta.protocolVersionKey: .string(version),
        MCPMeta.clientCapabilitiesKey: [:],
        MCPMeta.clientInfoKey: client,
    ]
    for (key, value) in extra { meta[key] = value }
    return .object(meta)
}

/// Params with stateless `_meta` merged in.
func stateless(_ params: [String: JSONValue] = [:], extra: [String: JSONValue] = [:]) -> JSONValue {
    var params = params
    params["_meta"] = statelessMeta(extra: extra)
    return .object(params)
}

extension MCPReply {
    var result: JSONValue? {
        if case .response(_, let result) = message { return result }
        return nil
    }

    var error: JSONRPCError? {
        if case .error(_, let error) = message { return error }
        return nil
    }
}
