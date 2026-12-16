import Foundation

/// A small, ordered JSON value for MCP client configuration (MCP-14).
///
/// Client configs are not BSON data, so this is deliberately tiny: strings, integers, arrays and objects whose key
/// order is kept exactly as written, which keeps generated snippets stable and diff-friendly.
public indirect enum MCPConfigValue: Sendable {
    case string(String)
    case integer(Int)
    case array([MCPConfigValue])
    case object([(key: String, value: MCPConfigValue)])

    /// Looks up a member of an object (nil for other values or missing keys).
    public subscript(key: String) -> MCPConfigValue? {
        guard case .object(let members) = self else { return nil }
        return members.last { $0.key == key }?.value
    }

    /// Compact JSON with no insignificant whitespace, the same shape `JSON.stringify` produces.
    public var compactJSON: String {
        switch self {
        case .string(let text): TextEscaping.jsonString(text)
        case .integer(let number): String(number)
        case .array(let items): "[" + items.map(\.compactJSON).joined(separator: ",") + "]"
        case .object(let members):
            "{" + members.map { TextEscaping.jsonString($0.key) + ":" + $0.value.compactJSON }.joined(separator: ",")
                + "}"
        }
    }

    /// Pretty JSON. `indent` is the indentation of the line the value starts on; nested levels add `unit`.
    public func prettyJSON(indent: String = "", unit: String = "  ") -> String {
        let inner = indent + unit
        switch self {
        case .string, .integer: return compactJSON
        case .array(let items):
            guard !items.isEmpty else { return "[]" }
            let lines = items.map { inner + $0.prettyJSON(indent: inner, unit: unit) }
            return "[\n" + lines.joined(separator: ",\n") + "\n" + indent + "]"
        case .object(let members):
            guard !members.isEmpty else { return "{}" }
            let lines = members.map {
                inner + TextEscaping.jsonString($0.key) + ": " + $0.value.prettyJSON(indent: inner, unit: unit)
            }
            return "{\n" + lines.joined(separator: ",\n") + "\n" + indent + "}"
        }
    }

    /// Converts a `JSONSerialization` result. Returns nil for values this type can't hold (floats, booleans, null).
    public init?(foundation value: Any) {
        switch value {
        case let text as String:
            self = .string(text)
        case let number as NSNumber:
            // Booleans bridge to NSNumber too; they are not integers in a config.
            guard CFGetTypeID(number) != CFBooleanGetTypeID(), let exact = Int(exactly: number.doubleValue),
                number.stringValue == String(exact)
            else { return nil }
            self = .integer(exact)
        case let items as [Any]:
            var converted: [MCPConfigValue] = []
            for item in items {
                guard let value = MCPConfigValue(foundation: item) else { return nil }
                converted.append(value)
            }
            self = .array(converted)
        case let dictionary as [String: Any]:
            var members: [(key: String, value: MCPConfigValue)] = []
            for key in dictionary.keys.sorted() {
                guard let value = dictionary[key].flatMap(MCPConfigValue.init(foundation:)) else { return nil }
                members.append((key, value))
            }
            self = .object(members)
        default:
            return nil
        }
    }
}

extension MCPConfigValue: Equatable {
    /// Semantic JSON equality: object member order does not matter, array order does.
    public static func == (lhs: MCPConfigValue, rhs: MCPConfigValue) -> Bool {
        switch (lhs, rhs) {
        case (.string(let a), .string(let b)): a == b
        case (.integer(let a), .integer(let b)): a == b
        case (.array(let a), .array(let b)): a == b
        case (.object(let a), .object(let b)):
            a.count == b.count
                && a.allSatisfy { member in b.contains { $0.key == member.key && $0.value == member.value } }
        default: false
        }
    }
}

/// Escaping for the formats client setup emits. Each function is exact, not "good enough", because a wrong escape
/// either breaks the user's config file or lets a crafted name break out of its context.
package enum TextEscaping {
    /// A JSON string literal (RFC 8259): quotes, backslashes and every C0 control character are escaped.
    package static func jsonString(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            case _ where scalar.value < 0x20: out += unicodeEscape(scalar, lowercase: true)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }

    /// A TOML basic string (TOML 1.0): like JSON, plus DEL, which TOML forbids unescaped.
    package static func tomlString(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            case _ where scalar.value < 0x20 || scalar.value == 0x7F: out += unicodeEscape(scalar, lowercase: false)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }

    /// A TOML key: bare when it only uses `A-Za-z0-9_-`, otherwise a quoted basic string.
    package static func tomlKey(_ key: String) -> String {
        let bare = !key.isEmpty && key.unicodeScalars.allSatisfy { isASCIIAlphanumeric($0) || $0 == "_" || $0 == "-" }
        return bare ? key : tomlString(key)
    }

    /// A POSIX shell word, safe in bash and zsh. Plain words stay readable; anything else is single-quoted, the one
    /// quoting form in which no character (`$`, backtick, `!`, `\`) is special.
    package static func shellWord(_ word: String) -> String {
        let plain =
            !word.isEmpty
            && word.unicodeScalars.allSatisfy { isASCIIAlphanumeric($0) || "-_./:@,+".unicodeScalars.contains($0) }
        return plain ? word : "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Percent-encodes every byte outside RFC 3986 "unreserved" (`A-Za-z0-9-._~`). Stricter than
    /// `encodeURIComponent`, so any decoder (URLSearchParams, Foundation, VS Code's `URI`) reads it back unchanged,
    /// and `+` can never be mistaken for a space.
    package static func percentEncoded(_ text: String) -> String {
        var out = ""
        for byte in text.utf8 {
            let scalar = Unicode.Scalar(byte)
            if isASCIIAlphanumeric(scalar) || "-._~".unicodeScalars.contains(scalar) {
                out.unicodeScalars.append(scalar)
            } else {
                out += "%" + hexByte(byte)
            }
        }
        return out
    }

    package static func isASCIIAlphanumeric(_ scalar: Unicode.Scalar) -> Bool {
        ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar) || ("0"..."9").contains(scalar)
    }

    private static func hexByte(_ byte: UInt8) -> String {
        let digits = Array("0123456789ABCDEF")
        return String([digits[Int(byte >> 4)], digits[Int(byte & 0x0F)]])
    }

    private static func unicodeEscape(_ scalar: Unicode.Scalar, lowercase: Bool) -> String {
        let hex = String(scalar.value, radix: 16, uppercase: !lowercase)
        return "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
    }
}
