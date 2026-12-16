import Foundation

/// A JSON-RPC 2.0 request id (string or integer).
public enum JSONRPCID: Sendable, Hashable {
    case int(Int64)
    case string(String)
}

/// A JSON-RPC error object.
public struct JSONRPCError: Error, Sendable, Hashable, Codable {
    public var code: Int
    public var message: String
    public var data: JSONValue?

    public init(code: Int, message: String, data: JSONValue? = nil) {
        self.code = code
        self.message = message
        self.data = data
    }

    public static let parseErrorCode = -32700
    public static let invalidRequestCode = -32600
    public static let methodNotFoundCode = -32601
    public static let invalidParamsCode = -32602
    public static let internalErrorCode = -32603
}

/// One JSON-RPC 2.0 message as it travels over stdio / the socket (one message per line).
public enum JSONRPCMessage: Sendable, Hashable {
    case request(id: JSONRPCID, method: String, params: JSONValue?)
    case notification(method: String, params: JSONValue?)
    case response(id: JSONRPCID, result: JSONValue)
    case error(id: JSONRPCID?, error: JSONRPCError)

    /// Parses one framed message. Throws a `JSONRPCError` suitable for sending back to the peer. Bodies nested
    /// deeper than `JSONValue.maxNestingDepth` are a parse error, refused before decoding.
    public static func decode(_ data: Data) throws(JSONRPCError) -> JSONRPCMessage {
        guard let value = JSONValue.decodeUntrusted(data) else {
            throw JSONRPCError(code: JSONRPCError.parseErrorCode, message: "Parse error")
        }
        guard case .object(let object) = value, object["jsonrpc"] == "2.0" else {
            throw JSONRPCError(code: JSONRPCError.invalidRequestCode, message: "Invalid Request")
        }
        let id = object["id"].flatMap(Self.id(from:))
        if let method = object["method"]?.stringValue {
            let params = object["params"]
            return id.map { .request(id: $0, method: method, params: params) }
                ?? .notification(method: method, params: params)
        }
        if let id, let result = object["result"] {
            return .response(id: id, result: result)
        }
        if let errorValue = object["error"], let error = try? Self.reencode(errorValue, as: JSONRPCError.self) {
            return .error(id: id, error: error)
        }
        throw JSONRPCError(code: JSONRPCError.invalidRequestCode, message: "Invalid Request")
    }

    /// Serializes the message as compact JSON with sorted keys (no embedded newlines).
    public func encoded() -> Data {
        var object: [String: JSONValue] = ["jsonrpc": "2.0"]
        switch self {
        case .request(let id, let method, let params):
            object["id"] = id.jsonValue
            object["method"] = .string(method)
            if let params { object["params"] = params }
        case .notification(let method, let params):
            object["method"] = .string(method)
            if let params { object["params"] = params }
        case .response(let id, let result):
            object["id"] = id.jsonValue
            object["result"] = result
        case .error(let id, let error):
            object["id"] = id?.jsonValue ?? .null
            var errorObject: [String: JSONValue] = ["code": .int(Int64(error.code)), "message": .string(error.message)]
            if let data = error.data { errorObject["data"] = data }
            object["error"] = .object(errorObject)
        }
        return JSONValue.object(object).serialized()
    }

    private static func id(from value: JSONValue) -> JSONRPCID? {
        switch value {
        case .int(let int): .int(int)
        case .string(let string): .string(string)
        default: nil
        }
    }

    private static func reencode<T: Decodable>(_ value: JSONValue, as type: T.Type) throws -> T {
        try JSONDecoder().decode(type, from: JSONEncoder().encode(value))
    }
}

extension JSONRPCID {
    var jsonValue: JSONValue {
        switch self {
        case .int(let value): .int(value)
        case .string(let value): .string(value)
        }
    }
}
