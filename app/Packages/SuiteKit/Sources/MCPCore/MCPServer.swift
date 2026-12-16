import Foundation
import MCPWire
import Synchronization
import os

/// The reply to one inbound message.
public struct MCPReply: Sendable, Hashable {
    /// The response to send, or `nil` (notifications, responses, cancelled requests).
    public var message: JSONRPCMessage?
    /// Set when the message was a legacy `initialize` that created a session.
    public var sessionID: String?

    public init(message: JSONRPCMessage? = nil, sessionID: String? = nil) {
        self.message = message
        self.sessionID = sessionID
    }
}

/// The MCP protocol engine. Transport-agnostic: a transport hands it one decoded message at a
/// time and sends back whatever it returns, plus anything passed to `emit` meanwhile (progress
/// and other notifications that belong to the request).
///
/// It serves both protocol eras side by side:
/// - **Legacy** (2025-06-18, 2025-11-25): `initialize` creates a session; `ping`, `tools/list`
///   and `tools/call` follow within it. Logging is not offered.
/// - **Stateless** (2026-07-28): each request carries its revision and client capabilities in
///   `_meta`; `server/discover`, `tools/list`, `tools/call`, `subscriptions/listen` and `ping` are
///   served, and every result carries `resultType`.
public final class MCPServer: Sendable {
    public let configuration: ServerConfiguration
    public let registry: ToolRegistry
    public let inFlight = InFlightRegistry()

    /// JSON-RPC code returned after `shutdown()`.
    public static let serverStoppedCode = JSONRPCError.applicationRangeStart
    /// The method recorded for a body that wasn't a JSON-RPC message.
    public static let invalidMessageMethod = "(invalid message)"
    /// The method recorded for a request the transport refused before reading a message from it.
    public static let refusedRequestMethod = "(refused request)"

    private struct Listener {
        var sessionID: String?
        var continuation: AsyncStream<JSONRPCMessage>.Continuation
    }

    private struct State {
        var sessions: [String: LegacySession] = [:]
        var listeners: [UUID: Listener] = [:]
        var useCounter: UInt64 = 0
        var stopped = false
    }

    private let state = Mutex(State())
    private let interceptor: (any ToolCallInterceptor)?
    private let observer: (any RequestObserver)?
    private let now: @Sendable () -> Date
    private let stopwatch: @Sendable () -> @Sendable () -> Duration
    private let logger = Logger(subsystem: "com.suite.mcp", category: "engine")

    /// - Parameters:
    ///   - interceptor: wraps every valid `tools/call` (the policy layer).
    ///   - observer: receives one record per request (the audit log).
    ///   - clock: measures durations. `now` stamps records with wall-clock time.
    public init<C: Clock>(
        configuration: ServerConfiguration, registry: ToolRegistry, interceptor: (any ToolCallInterceptor)? = nil,
        observer: (any RequestObserver)? = nil, clock: C = ContinuousClock(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) where C.Duration == Duration {
        self.configuration = configuration
        self.registry = registry
        self.interceptor = interceptor
        self.observer = observer
        self.now = now
        self.stopwatch = {
            let start = clock.now
            return { start.duration(to: clock.now) }
        }
        registry.addObserver { [weak self] in self?.sendToolListChanged() }
    }

    // MARK: - Transport-facing API

    /// Handles one message from a peer.
    public func handle(
        _ message: JSONRPCMessage, connection: ConnectionContext,
        emit: @escaping @Sendable (JSONRPCMessage) async -> Void = { _ in }
    ) async -> MCPReply {
        switch message {
        case .request(let id, let method, let params):
            return await handleRequest(id: id, method: method, params: params, connection: connection, emit: emit)
        case .notification(let method, let params):
            handleNotification(method: method, params: params, connection: connection)
            return MCPReply()
        case .response, .error:
            // The server never sends requests to clients, so there is nothing to match these to.
            return MCPReply()
        }
    }

    /// Whether `method`'s response is a stream of notifications (SSE on HTTP).
    public static func isStreamingMethod(_ method: String) -> Bool {
        EraRules.streamingMethods.contains(method)
    }

    /// Whether a legacy session with this id exists.
    public func hasSession(_ id: String) -> Bool {
        state.withLock { $0.sessions[id] != nil }
    }

    /// Ends a legacy session (for example on HTTP DELETE or when a stream transport closes).
    public func endSession(_ id: String) {
        let continuations = state.withLock { state in
            state.sessions.removeValue(forKey: id)
            let ids = state.listeners.filter { $0.value.sessionID == id }.map(\.key)
            return ids.compactMap { state.listeners.removeValue(forKey: $0)?.continuation }
        }
        continuations.forEach { $0.finish() }
    }

    /// Server-initiated notifications for a legacy session, for transports that keep a stream
    /// open to the client. `nil` when the session doesn't exist.
    public func notifications(forSession id: String) -> AsyncStream<JSONRPCMessage>? {
        let (stream, continuation) = AsyncStream<JSONRPCMessage>.makeStream(bufferingPolicy: .bufferingNewest(64))
        let added = state.withLock { state in
            guard state.sessions[id] != nil, !state.stopped else { return false }
            state.listeners[UUID()] = Listener(sessionID: id, continuation: continuation)
            return true
        }
        guard added else { return nil }
        return stream
    }

    /// Tells every listening client that the tool list changed. The registry triggers this.
    public func sendToolListChanged() {
        broadcast(.notification(method: "notifications/tools/list_changed", params: nil))
    }

    /// Cancels every request, ends every stream and session, and refuses further requests.
    public func shutdown() {
        let continuations = state.withLock { state in
            state.stopped = true
            state.sessions.removeAll()
            defer { state.listeners.removeAll() }
            return state.listeners.values.map(\.continuation)
        }
        inFlight.cancelAll()
        continuations.forEach { $0.finish() }
    }

    /// Number of live legacy sessions.
    public var sessionCount: Int { state.withLock { $0.sessions.count } }

    /// Records a message the transport refused before it reached `handle` (a body that isn't JSON-RPC, headers that
    /// contradict it, a missing session), so every request a peer sends leaves one record. `message` is nil when the
    /// body couldn't be parsed. A parsed message that isn't a request (a notification, a response) isn't recorded:
    /// `handle` never records those either.
    public func recordRejected(_ message: JSONRPCMessage?, error: JSONRPCError, connection: ConnectionContext) async {
        var record = RequestRecord(
            requestID: .string(""), method: Self.invalidMessageMethod, connection: connection, startedAt: now(),
            outcome: .protocolError(error.code))
        if let message {
            guard case .request(let id, let method, let params) = message else { return }
            record.requestID = id
            record.method = RequestRecord.recordable(method)
            if let params {
                record.client = ClientInfo(json: MCPMeta.peek(MCPMeta.clientInfoKey, in: params))
                if method == "tools/call" {
                    record.toolName = params["name"]?.stringValue.map(RequestRecord.recordable)
                    record.arguments = params["arguments"]
                }
            }
        }
        await observer?.requestCompleted(record)
    }

    /// Records a request the transport refused before reading a message from it (an HTTP 405 or 413 to a peer that
    /// presented a valid credential, for example), so it leaves a record too.
    public func recordRefused(status: Int, connection: ConnectionContext) async {
        await observer?.requestCompleted(
            RequestRecord(
                requestID: .string(""), method: Self.refusedRequestMethod, connection: connection, startedAt: now(),
                outcome: .transportRefused(status)))
    }

    // MARK: - Requests

    private func handleRequest(
        id: JSONRPCID, method: String, params: JSONValue?, connection: ConnectionContext,
        emit: @escaping @Sendable (JSONRPCMessage) async -> Void
    ) async -> MCPReply {
        let elapsed = stopwatch()
        var record = RequestRecord(
            requestID: id, method: RequestRecord.recordable(method), connection: connection, startedAt: now())
        let (reply, outcome) = await dispatch(
            id: id, method: method, params: params, connection: connection, emit: emit, record: &record)
        record.duration = elapsed()
        record.outcome = outcome
        await observer?.requestCompleted(record)
        return reply
    }

    private func dispatch(
        id: JSONRPCID, method: String, params: JSONValue?, connection: ConnectionContext,
        emit: @escaping @Sendable (JSONRPCMessage) async -> Void, record: inout RequestRecord
    ) async -> (MCPReply, RequestOutcome) {
        func failure(_ error: JSONRPCError) -> (MCPReply, RequestOutcome) {
            (MCPReply(message: .error(id: id, error: error)), .protocolError(error.code))
        }
        if state.withLock({ $0.stopped }) {
            return failure(JSONRPCError(code: Self.serverStoppedCode, message: "The MCP server has stopped"))
        }
        if params != nil, params?.objectValue == nil {
            return failure(JSONRPCError(code: JSONRPCError.invalidParamsCode, message: "params must be an object"))
        }
        if method == "initialize", MCPMeta.peek(MCPMeta.protocolVersionKey, in: params) == nil {
            return initialize(id: id, params: params, record: &record)
        }
        let envelope: RequestEnvelope
        switch route(method: method, params: params, connection: connection) {
        case .success(let value): envelope = value
        case .failure(let error): return failure(error)
        }
        record.protocolVersion = envelope.version
        record.client = envelope.client
        guard EraRules.serves(method, in: envelope.era) else {
            return failure(
                JSONRPCError(
                    code: JSONRPCError.methodNotFoundCode,
                    message: "Method not found: \(RequestRecord.recordable(method))"))
        }
        switch method {
        case "ping":
            return (reply(id, EraRules.finish([:], era: envelope.era)), .succeeded)
        case "server/discover":
            return (reply(id, discover(envelope)), .succeeded)
        case "tools/list":
            let tools = registry.definitions.map(\.jsonValue)
            let result = EraRules.cacheable(["tools": .array(tools)], era: envelope.era, configuration: configuration)
            return (reply(id, EraRules.finish(result, era: envelope.era)), .succeeded)
        case "tools/call":
            return await callTool(
                id: id, params: params, envelope: envelope, connection: connection, emit: emit, record: &record)
        default:  // subscriptions/listen, the only other method `serves` admits
            return await listen(id: id, envelope: envelope, connection: connection, emit: emit)
        }
    }

    private func reply(_ id: JSONRPCID, _ result: JSONValue) -> MCPReply {
        MCPReply(message: .response(id: id, result: result))
    }

    /// Decides the era of a non-`initialize` request.
    private func route(
        method: String, params: JSONValue?, connection: ConnectionContext
    ) -> Result<RequestEnvelope, JSONRPCError> {
        if let stateless = EraRules.statelessEnvelope(params: params, configuration: configuration) {
            return stateless
        }
        if let sessionID = connection.sessionID {
            let session: LegacySession? = state.withLock { state in
                state.useCounter += 1
                state.sessions[sessionID]?.lastUsed = state.useCounter
                return state.sessions[sessionID]
            }
            guard let session else {
                return .failure(
                    JSONRPCError(
                        code: JSONRPCError.invalidRequestCode, message: "Unknown or expired session; send initialize"))
            }
            return .success(
                RequestEnvelope(
                    era: .legacy, version: session.version, client: session.client,
                    capabilities: session.capabilities))
        }
        // Without a session only discovery-style requests make sense: `server/discover` and
        // `ping` (which legacy clients may send before `initialize`).
        if method == "server/discover", let newest = configuration.statelessVersions.first {
            return .success(RequestEnvelope(era: .stateless, version: newest, client: nil, capabilities: [:]))
        }
        if method == "ping", let newest = configuration.legacyVersions.first {
            return .success(RequestEnvelope(era: .legacy, version: newest, client: nil, capabilities: [:]))
        }
        return .failure(
            JSONRPCError(
                code: JSONRPCError.invalidRequestCode,
                message:
                    "No session: send initialize first, or include _meta \"\(MCPMeta.protocolVersionKey)\""))
    }

    // MARK: - Legacy handshake

    private func initialize(id: JSONRPCID, params: JSONValue?, record: inout RequestRecord) -> (
        MCPReply, RequestOutcome
    ) {
        guard let requested = params?["protocolVersion"]?.stringValue else {
            let error = JSONRPCError(code: JSONRPCError.invalidParamsCode, message: "Missing protocolVersion")
            return (MCPReply(message: .error(id: id, error: error)), .protocolError(error.code))
        }
        guard let version = EraRules.negotiateLegacy(requested, configuration: configuration) else {
            let error = EraRules.unsupportedVersion(requested: .string(requested), configuration: configuration)
            return (MCPReply(message: .error(id: id, error: error)), .protocolError(error.code))
        }
        let client = ClientInfo(json: params?["clientInfo"])
        record.client = client
        record.protocolVersion = version
        let sessionID = Self.makeSessionID()
        let limit = configuration.maxLegacySessions
        let evicted: [String] = state.withLock { state in
            state.useCounter += 1
            state.sessions[sessionID] = LegacySession(
                id: sessionID, version: version, client: client, capabilities: params?["capabilities"] ?? [:],
                lastUsed: state.useCounter)
            let excess = state.sessions.count - limit
            guard excess > 0 else { return [] }
            return state.sessions.values.sorted { $0.lastUsed < $1.lastUsed }.prefix(excess).map(\.id)
        }
        evicted.forEach(endSession)
        var result: [String: JSONValue] = [
            "protocolVersion": .string(version.rawValue),
            "capabilities": capabilities,
            "serverInfo": configuration.serverInfo,
        ]
        if let instructions = configuration.instructions { result["instructions"] = .string(instructions) }
        return (MCPReply(message: .response(id: id, result: .object(result)), sessionID: sessionID), .succeeded)
    }

    private var capabilities: JSONValue { ["tools": ["listChanged": true]] }

    private static func makeSessionID() -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<4).map { _ in String(generator.next() as UInt64, radix: 16) }.joined(separator: "-")
    }

    // MARK: - Stateless discovery

    private func discover(_ envelope: RequestEnvelope) -> JSONValue {
        var result: [String: JSONValue] = [
            "supportedVersions": .array(configuration.supportedVersions.map { .string($0.rawValue) }),
            "capabilities": capabilities,
            MCPMeta.memberName: [MCPMeta.serverInfoKey: configuration.serverInfo],
        ]
        if let instructions = configuration.instructions { result["instructions"] = .string(instructions) }
        return EraRules.finish(
            EraRules.cacheable(result, era: envelope.era, configuration: configuration), era: envelope.era)
    }

    // MARK: - tools/call

    private func callTool(
        id: JSONRPCID, params: JSONValue?, envelope: RequestEnvelope, connection: ConnectionContext,
        emit: @escaping @Sendable (JSONRPCMessage) async -> Void, record: inout RequestRecord
    ) async -> (MCPReply, RequestOutcome) {
        func invalid(_ message: String) -> (MCPReply, RequestOutcome) {
            let error = JSONRPCError(code: JSONRPCError.invalidParamsCode, message: message)
            return (MCPReply(message: .error(id: id, error: error)), .protocolError(error.code))
        }
        guard let name = params?["name"]?.stringValue else { return invalid("Missing tool name") }
        record.toolName = RequestRecord.recordable(name)
        guard let tool = registry.tool(named: name) else {
            return invalid("Unknown tool: \(RequestRecord.recordable(name))")
        }
        let rawArguments = params?["arguments"] ?? [:]
        record.arguments = rawArguments
        guard let arguments = rawArguments.objectValue else { return invalid("arguments must be an object") }

        let definition = tool.definition
        let violations = definition.inputSchema.validate(rawArguments)
        guard violations.isEmpty else {
            let message = violations.map(\.description).joined(separator: "; ")
            let result = finalize(ToolResult(failure: ToolFailure(.invalidArgument, message)), definition: definition)
            return (
                reply(id, EraRules.finish(result.jsonValue.objectValue ?? [:], era: envelope.era)),
                .toolError(.invalidArgument)
            )
        }

        let progress = ProgressReporter(token: MCPMeta.peek(MCPMeta.progressTokenKey, in: params), emit: emit)
        let context = ToolContext(
            requestID: id, toolName: name, protocolVersion: envelope.version, client: envelope.client,
            clientCapabilities: envelope.capabilities, connection: connection, progress: progress,
            annotations: record.annotations)
        let call = ToolCall(definition: definition, arguments: arguments, annotations: record.annotations)
        let interceptor = self.interceptor
        let inFlight = self.inFlight
        let mayChange = definition.annotations?.readOnlyHint != true
        let scope = connection.cancellationScope
        // A call whose client is already gone (the transport cancelled it) is recorded as cancelled and never runs.
        guard !Task.isCancelled else { return (MCPReply(), .cancelled) }
        // Registered before anything runs, so a reused id is refused first and a cancel always finds the call.
        let slot = TaskSlot()
        guard inFlight.begin(scope: scope, id: id, sender: sender(connection, envelope), cancel: { slot.cancel() })
        else {
            let error = JSONRPCError(code: JSONRPCError.invalidRequestCode, message: "Request id is already in use")
            return (MCPReply(message: .error(id: id, error: error)), .protocolError(error.code))
        }
        let task = Task {
            let proceed: @Sendable (ToolCall, ToolContext) async -> ToolResult = { call, context in
                if mayChange {
                    // A call cancelled before it changes anything (its client went away, say) never starts.
                    guard !Task.isCancelled, inFlight.startChange(scope: scope, id: id) else {
                        return ToolResult(failure: ToolFailure(.cancelled, "The request was cancelled."))
                    }
                    context.annotations[ChangeStartedKey.self] = true
                }
                do throws(ToolFailure) {
                    return try await tool.call(call.arguments, context: context)
                } catch {
                    return ToolResult(failure: error)
                }
            }
            if let interceptor {
                return await interceptor.intercept(call, context: context, proceed: proceed)
            }
            return await proceed(call, context)
        }
        slot.fill(task)
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            // Through the registry, so a write that hasn't started yet can't start afterwards (`startChange`).
            inFlight.cancel(scope: scope, id: id)
        }
        progress.finish()
        let cancelled = inFlight.end(scope: scope, id: id) || task.isCancelled
        let finished = finalize(result, definition: definition)
        let outcome: RequestOutcome =
            finished.isError ? .toolError(finished.errorCode ?? .internalError) : .succeeded
        if cancelled {
            // No reply after a cancel. A tool that still succeeded did its work (a committed write), so the
            // audit log records that rather than hiding it as cancelled; tools that stop early return an error.
            logger.debug("tools/call \(name, privacy: .public) cancelled")
            return (MCPReply(), outcome == .succeeded ? .succeeded : .cancelled)
        }
        return (reply(id, EraRules.finish(finished.jsonValue.objectValue ?? [:], era: envelope.era)), outcome)
    }

    /// Tools that declare an `outputSchema` always return `structuredContent` (Cursor rejects
    /// results without it), so errors get the default error object.
    private func finalize(_ result: ToolResult, definition: ToolDefinition) -> ToolResult {
        guard definition.outputSchema != nil, result.structuredContent == nil, result.isError else { return result }
        var result = result
        let message = result.errorMessage ?? ""
        result.structuredContent = ToolFailure(result.errorCode ?? .internalError, message).errorObject
        return result
    }

    // MARK: - subscriptions/listen

    private func listen(
        id: JSONRPCID, envelope: RequestEnvelope, connection: ConnectionContext,
        emit: @escaping @Sendable (JSONRPCMessage) async -> Void
    ) async -> (MCPReply, RequestOutcome) {
        let (stream, continuation) = AsyncStream<JSONRPCMessage>.makeStream(bufferingPolicy: .bufferingNewest(64))
        let listenerID = UUID()
        let scope = connection.cancellationScope
        let registered = state.withLock { state in
            guard !state.stopped else { return false }
            state.listeners[listenerID] = Listener(sessionID: nil, continuation: continuation)
            return true
        }
        guard registered,
            inFlight.begin(
                scope: scope, id: id, sender: sender(connection, envelope), cancel: { continuation.finish() })
        else {
            _ = state.withLock { $0.listeners.removeValue(forKey: listenerID) }
            let error = JSONRPCError(code: JSONRPCError.invalidRequestCode, message: "Request id is already in use")
            return (MCPReply(message: .error(id: id, error: error)), .protocolError(error.code))
        }
        await withTaskCancellationHandler {
            for await notification in stream { await emit(notification) }
        } onCancel: {
            continuation.finish()
        }
        _ = state.withLock { $0.listeners.removeValue(forKey: listenerID) }
        let cancelled = inFlight.end(scope: scope, id: id) || Task.isCancelled
        if cancelled { return (MCPReply(), .cancelled) }
        return (reply(id, EraRules.finish([:], era: envelope.era)), .succeeded)
    }

    private func broadcast(_ notification: JSONRPCMessage) {
        let continuations = state.withLock { $0.listeners.values.map(\.continuation) }
        for continuation in continuations { continuation.yield(notification) }
    }

    // MARK: - Notifications

    private func handleNotification(method: String, params: JSONValue?, connection: ConnectionContext) {
        switch method {
        case "notifications/initialized":
            guard let sessionID = connection.sessionID else { return }
            state.withLock { $0.sessions[sessionID]?.initialized = true }
        case "notifications/cancelled":
            guard let requestID = params?["requestId"].flatMap(JSONRPCID.init(json:)) else { return }
            if inFlight.cancel(scope: connection.cancellationScope, id: requestID) { return }
            // A transport that serves one request at a time per connection (HTTP) carries a stateless client's
            // cancel on another connection than its request. Sessions are matched by their id alone.
            guard connection.sessionID == nil else { return }
            let client = ClientInfo(json: MCPMeta.peek(MCPMeta.clientInfoKey, in: params))
            inFlight.cancel(id: requestID, sentBy: Self.sender(connection, client: client))
        default:
            // Progress from the client, roots changes and unknown notifications need no action.
            break
        }
    }

    /// Whether a legacy session finished its handshake (`notifications/initialized`).
    public func isSessionInitialized(_ id: String) -> Bool {
        state.withLock { $0.sessions[id]?.initialized ?? false }
    }

    /// Who sent a stateless request, for cancels from other connections; nil for a session's request.
    private func sender(_ connection: ConnectionContext, _ envelope: RequestEnvelope) -> InFlightRegistry.Sender? {
        guard connection.sessionID == nil else { return nil }
        return Self.sender(connection, client: envelope.client)
    }

    private static func sender(_ connection: ConnectionContext, client: ClientInfo?) -> InFlightRegistry.Sender {
        InFlightRegistry.Sender(
            credential: connection.credentialScope, client: client.map { "\($0.name)|\($0.version ?? "")" })
    }
}

/// The Task serving a tool call, which a cancel may reach before the Task exists: the call is registered first.
private final class TaskSlot: Sendable {
    private let state = Mutex<(task: Task<ToolResult, Never>?, cancelled: Bool)>((nil, false))

    func cancel() {
        state.withLock { state in
            state.cancelled = true
            return state.task
        }?.cancel()
    }

    func fill(_ task: Task<ToolResult, Never>) {
        let cancelled = state.withLock { state in
            state.task = task
            return state.cancelled
        }
        if cancelled { task.cancel() }
    }
}
