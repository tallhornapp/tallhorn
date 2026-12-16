import Foundation

/// Reading and writing the `_meta` object that MCP carries inside `params` and results.
public enum MCPMeta {
    /// Protocol revision of a stateless (2026-07-28) request.
    public static let protocolVersionKey = "io.modelcontextprotocol/protocolVersion"
    /// Client capabilities of a stateless request.
    public static let clientCapabilitiesKey = "io.modelcontextprotocol/clientCapabilities"
    /// Self-reported client name and version of a stateless request.
    public static let clientInfoKey = "io.modelcontextprotocol/clientInfo"
    /// Server name and version on stateless results.
    public static let serverInfoKey = "io.modelcontextprotocol/serverInfo"
    /// Progress token a client attaches to a request that wants `notifications/progress`.
    public static let progressTokenKey = "progressToken"
    /// The member name under which metadata travels.
    public static let memberName = "_meta"

    /// The `_meta` object inside `params`, or an empty object when there is none.
    public static func peek(_ params: JSONValue?) -> [String: JSONValue] {
        params?[memberName]?.objectValue ?? [:]
    }

    /// One `_meta` entry inside `params`.
    public static func peek(_ key: String, in params: JSONValue?) -> JSONValue? {
        peek(params)[key]
    }

    /// Returns `params` with `entries` merged into its `_meta`, replacing existing keys.
    /// `nil` or non-object params become an object that holds only `_meta`.
    public static func stamp(_ params: JSONValue?, with entries: [String: JSONValue]) -> JSONValue {
        var object = params?.objectValue ?? [:]
        var meta = object[memberName]?.objectValue ?? [:]
        for (key, value) in entries { meta[key] = value }
        object[memberName] = .object(meta)
        return .object(object)
    }
}

extension JSONRPCError {
    /// An HTTP header disagrees with the message body (2026-07-28 streamable HTTP).
    public static let headerMismatchCode = -32020
    /// The request names a protocol revision the server doesn't speak.
    public static let unsupportedProtocolVersionCode = -32022
    /// Start of the range reserved for application-level protocol faults (and below).
    public static let applicationRangeStart = -33000
}

extension JSONRPCMessage {
    /// The id of a request, response or error; `nil` for notifications.
    public var id: JSONRPCID? {
        switch self {
        case .request(let id, _, _): id
        case .response(let id, _): id
        case .error(let id, _): id
        case .notification: nil
        }
    }

    /// The method of a request or notification.
    public var method: String? {
        switch self {
        case .request(_, let method, _), .notification(let method, _): method
        case .response, .error: nil
        }
    }

    /// The params of a request or notification.
    public var params: JSONValue? {
        switch self {
        case .request(_, _, let params), .notification(_, let params): params
        case .response, .error: nil
        }
    }
}

extension JSONRPCID {
    /// The id as it appears on the wire.
    public var json: JSONValue { jsonValue }

    /// Parses an id from the wire (`requestId` of `notifications/cancelled`, for example).
    public init?(json: JSONValue) {
        switch json {
        case .int(let value): self = .int(value)
        case .string(let value): self = .string(value)
        default: return nil
        }
    }
}
