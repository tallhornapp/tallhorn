import Foundation
import MCPWire

/// How a request ended.
public enum RequestOutcome: Sendable, Hashable {
    /// A normal result (for `tools/call`, a result with `isError == false`).
    case succeeded
    /// A `tools/call` that returned an `isError` result.
    case toolError(ToolErrorCode)
    /// A JSON-RPC error response.
    case protocolError(Int)
    /// Cancelled by the client or the transport; no response was sent.
    case cancelled
    /// The transport refused the request before reading it as a message, with this status (an HTTP 405 or 413, for
    /// example).
    case transportRefused(Int)
}

/// A summary of one handled request, produced exactly once per request.
public struct RequestRecord: Sendable {
    public var requestID: JSONRPCID
    public var method: String
    /// The tool name for `tools/call` requests.
    public var toolName: String?
    /// Raw, unredacted tool arguments. Observers must redact before persisting them.
    public var arguments: JSONValue?
    public var protocolVersion: ProtocolVersion?
    public var client: ClientInfo?
    public var connection: ConnectionContext
    public var startedAt: Date
    public var duration: Duration
    public var outcome: RequestOutcome
    public var annotations: RequestAnnotations

    public init(
        requestID: JSONRPCID, method: String, toolName: String? = nil, arguments: JSONValue? = nil,
        protocolVersion: ProtocolVersion? = nil, client: ClientInfo? = nil, connection: ConnectionContext,
        startedAt: Date, duration: Duration = .zero, outcome: RequestOutcome = .succeeded,
        annotations: RequestAnnotations = RequestAnnotations()
    ) {
        self.requestID = requestID
        self.method = method
        self.toolName = toolName
        self.arguments = arguments
        self.protocolVersion = protocolVersion
        self.client = client
        self.connection = connection
        self.startedAt = startedAt
        self.duration = duration
        self.outcome = outcome
        self.annotations = annotations
    }

    /// The most Unicode scalars of a method or tool name a record keeps: peers choose them, and a request refused
    /// before it reached a tool can carry megabytes of one.
    public static let maxNameLength = 128

    /// `name` as a record keeps it: at most `maxNameLength` scalars, a cut marked "…". Scalars, not Characters: one
    /// Character can carry any number of combining marks.
    public static func recordable(_ name: String) -> String {
        guard !name.unicodeScalars.dropFirst(maxNameLength).isEmpty else { return name }
        return String(String.UnicodeScalarView(name.unicodeScalars.prefix(maxNameLength - 1))) + "…"
    }
}

/// Receives one record per request (the audit log). Called before the response is returned.
public protocol RequestObserver: Sendable {
    func requestCompleted(_ record: RequestRecord) async
}
