import Foundation

/// Errors raised while turning bytes into a `JSONValue`.
public struct JSONParseError: Error, Sendable, Hashable {
    public var message: String

    public init(message: String) { self.message = message }
}

extension JSONValue {
    /// The deepest nesting of arrays and objects accepted from a peer. Decoding recurses once per level, and peer
    /// input is decoded on the cooperative pool, whose small thread stacks overflow at roughly 290 levels: a crash
    /// any client holding the token could cause. Real MCP messages nest a few dozen levels at most.
    public static let maxNestingDepth = 128

    /// Parses UTF-8 JSON text. Integers stay `.int`, fractional numbers become `.double`. Text nested deeper than
    /// `maxNestingDepth`, or not in UTF-8, is invalid.
    public static func parse(_ data: Data) throws(JSONParseError) -> JSONValue {
        guard let value = decodeUntrusted(data) else { throw JSONParseError(message: "Invalid JSON") }
        return value
    }

    /// Decodes JSON from a peer, or nil when it isn't valid, isn't UTF-8 or nests too deeply. The depth is checked
    /// before decoding, so hostile input never reaches the recursive decoder.
    static func decodeUntrusted(_ data: Data) -> JSONValue? {
        guard !nestsTooDeeply(data, limit: maxNestingDepth) else { return nil }
        return try? JSONDecoder().decode(JSONValue.self, from: data)
    }

    /// Whether `data` opens more than `limit` arrays and objects at once, or isn't UTF-8 JSON. One linear pass that
    /// skips string contents the way a JSON parser does, so it never counts fewer levels than the decoder would
    /// recurse into.
    ///
    /// The decoder also accepts UTF-16 and UTF-32, where a character's bytes can look like `"` or `[` and throw the
    /// count off. Those encodings always contain zero bytes (JSON's structural characters are ASCII), and UTF-8 JSON
    /// never does, so a zero byte refuses the text.
    static func nestsTooDeeply(_ data: Data, limit: Int) -> Bool {
        var depth = 0
        var inString = false
        var escaped = false
        for byte in data {
            if byte == 0 { return true }
            if inString {
                if escaped {
                    escaped = false
                } else if byte == UInt8(ascii: "\\") {
                    escaped = true
                } else if byte == UInt8(ascii: "\"") {
                    inString = false
                }
                continue
            }
            switch byte {
            case UInt8(ascii: "\""):
                inString = true
            case UInt8(ascii: "["), UInt8(ascii: "{"):
                depth += 1
                if depth > limit { return true }
            case UInt8(ascii: "]"), UInt8(ascii: "}"):
                // A stray closer is invalid JSON the decoder rejects; never let it lower the count below zero.
                depth = max(0, depth - 1)
            default:
                break
            }
        }
        return false
    }

    /// Parses JSON text held in a string.
    public static func parse(_ text: String) throws(JSONParseError) -> JSONValue {
        try parse(Data(text.utf8))
    }

    /// Compact JSON with sorted keys and no embedded newlines, so the output is deterministic and
    /// safe to frame one message per line. Integers are written without a fraction and doubles
    /// with one, so `.int` and `.double` survive a round trip. Non-finite doubles become `null`
    /// because JSON cannot represent them.
    public func serialized() -> Data {
        var output = ""
        Self.write(self, into: &output)
        return Data(output.utf8)
    }

    /// `serialized()` as a string.
    public var jsonText: String {
        var output = ""
        Self.write(self, into: &output)
        return output
    }

    private static func write(_ value: JSONValue, into output: inout String) {
        switch value {
        case .null: output += "null"
        case .bool(let bool): output += bool ? "true" : "false"
        case .int(let int): output += String(int)
        case .double(let double): output += format(double)
        case .string(let string): writeString(string, into: &output)
        case .array(let array):
            output += "["
            for (index, element) in array.enumerated() {
                if index > 0 { output += "," }
                write(element, into: &output)
            }
            output += "]"
        case .object(let object):
            output += "{"
            for (index, key) in object.keys.sorted().enumerated() {
                if index > 0 { output += "," }
                writeString(key, into: &output)
                output += ":"
                // The key comes from the dictionary itself, so the lookup always succeeds.
                write(object[key] ?? .null, into: &output)
            }
            output += "}"
        }
    }

    private static func format(_ double: Double) -> String {
        guard double.isFinite else { return "null" }
        if double == double.rounded(), abs(double) < 1e15 {
            return String(format: "%.1f", double)
        }
        return "\(double)"
    }

    private static func writeString(_ string: String, into output: inout String) {
        output += "\""
        for scalar in string.unicodeScalars {
            switch scalar {
            case "\"": output += "\\\""
            case "\\": output += "\\\\"
            case "\n": output += "\\n"
            case "\r": output += "\\r"
            case "\t": output += "\\t"
            case "\u{2028}": output += "\\u2028"
            case "\u{2029}": output += "\\u2029"
            default:
                if scalar.value < 0x20 {
                    output += String(format: "\\u%04x", scalar.value)
                } else {
                    output.unicodeScalars.append(scalar)
                }
            }
        }
        output += "\""
    }
}

extension JSONValue {
    public var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    /// The value as a double, widening integers.
    public var doubleValue: Double? {
        switch self {
        case .double(let value): value
        case .int(let value): Double(value)
        default: nil
        }
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    public var isNull: Bool { self == .null }

    /// The JSON Schema type name of the value (`integer` for `.int`, `number` for `.double`).
    public var typeName: String {
        switch self {
        case .null: "null"
        case .bool: "boolean"
        case .int: "integer"
        case .double: "number"
        case .string: "string"
        case .array: "array"
        case .object: "object"
        }
    }
}
