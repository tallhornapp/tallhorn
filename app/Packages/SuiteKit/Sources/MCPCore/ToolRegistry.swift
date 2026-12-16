import Foundation
import MCPWire
import Synchronization

/// A tool an app exposes over MCP.
public protocol MCPTool: Sendable {
    var definition: ToolDefinition { get }

    /// Runs the tool. `arguments` has already passed `definition.inputSchema`. Throw a
    /// `ToolFailure` for execution problems; they become `isError` results.
    func call(_ arguments: [String: JSONValue], context: ToolContext) async throws(ToolFailure) -> ToolResult
}

/// A tool built from a closure, for small tools and tests.
public struct ClosureTool: MCPTool {
    public let definition: ToolDefinition
    private let body: @Sendable ([String: JSONValue], ToolContext) async throws(ToolFailure) -> ToolResult

    public init(
        _ definition: ToolDefinition,
        body: @escaping @Sendable ([String: JSONValue], ToolContext) async throws(ToolFailure) -> ToolResult
    ) {
        self.definition = definition
        self.body = body
    }

    public func call(_ arguments: [String: JSONValue], context: ToolContext) async throws(ToolFailure) -> ToolResult {
        try await body(arguments, context)
    }
}

/// A validated call on its way to a tool.
public struct ToolCall: Sendable {
    public let definition: ToolDefinition
    public let arguments: [String: JSONValue]
    /// The request's annotations, shared with its `ToolContext`: what a policy decides about this call (a count it
    /// showed the user, say) travels with this call alone and ends with it.
    public let annotations: RequestAnnotations

    public init(
        definition: ToolDefinition, arguments: [String: JSONValue],
        annotations: RequestAnnotations = RequestAnnotations()
    ) {
        self.definition = definition
        self.arguments = arguments
        self.annotations = annotations
    }
}

/// Wraps every valid `tools/call` (policy, confirmation, redaction). It either returns a result
/// itself (a denial) or calls `proceed` to run the tool.
public protocol ToolCallInterceptor: Sendable {
    func intercept(
        _ call: ToolCall, context: ToolContext,
        proceed: @Sendable (ToolCall, ToolContext) async -> ToolResult
    ) async -> ToolResult
}

/// The set of tools a server offers. The list is the same for every client and sorted by name.
///
/// Changes notify observers, which the server turns into `notifications/tools/list_changed`.
public final class ToolRegistry: Sendable {
    private struct State {
        var tools: [String: any MCPTool] = [:]
        var observers: [UUID: @Sendable () -> Void] = [:]
    }

    private let state = Mutex(State())

    public init() {}

    /// Registers tools, validating each definition. Registers nothing if any fails.
    public func register(_ tools: [any MCPTool]) throws(ToolRegistryError) {
        for tool in tools { try tool.definition.validate() }
        let observers = try state.withLock { (state) throws(ToolRegistryError) -> [@Sendable () -> Void] in
            var names = Set(state.tools.keys)
            for tool in tools where !names.insert(tool.definition.name).inserted {
                throw .duplicateName(tool.definition.name)
            }
            for tool in tools { state.tools[tool.definition.name] = tool }
            return Array(state.observers.values)
        }
        if !tools.isEmpty { observers.forEach { $0() } }
    }

    /// Registers one tool.
    public func register(_ tool: any MCPTool) throws(ToolRegistryError) {
        try register([tool])
    }

    /// Removes a tool. Returns whether it was registered.
    @discardableResult
    public func unregister(_ name: String) -> Bool {
        let (removed, observers) = state.withLock { state in
            (state.tools.removeValue(forKey: name) != nil, Array(state.observers.values))
        }
        if removed { observers.forEach { $0() } }
        return removed
    }

    /// The registered tool called `name`.
    public func tool(named name: String) -> (any MCPTool)? {
        state.withLock { $0.tools[name] }
    }

    /// Definitions sorted by name.
    public var definitions: [ToolDefinition] {
        state.withLock { $0.tools.values.map(\.definition) }.sorted { $0.name < $1.name }
    }

    /// Calls `observer` after every change. Returns a token for `removeObserver`.
    @discardableResult
    public func addObserver(_ observer: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID()
        state.withLock { $0.observers[id] = observer }
        return id
    }

    /// Stops calling an observer added with `addObserver`.
    public func removeObserver(_ id: UUID) {
        _ = state.withLock { $0.observers.removeValue(forKey: id) }
    }
}
