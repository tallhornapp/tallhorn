import Foundation
import MCPCore
import MCPWire

/// A case-insensitive glob over field names, where `*` matches any run of characters.
public struct FieldPattern: Sendable, Hashable, CustomStringConvertible {
    public let pattern: String
    private let characters: [Character]

    public init(_ pattern: String) {
        self.pattern = pattern
        self.characters = Array(pattern.lowercased())
    }

    public var description: String { pattern }

    /// Whether `name` matches the whole pattern.
    public func matches(_ name: String) -> Bool {
        let text = Array(name.lowercased())
        var patternIndex = 0
        var textIndex = 0
        var starIndex: Int?
        var starTextIndex = 0
        while textIndex < text.count {
            if patternIndex < characters.count, characters[patternIndex] != "*",
                characters[patternIndex] == text[textIndex]
            {
                patternIndex += 1
                textIndex += 1
            } else if patternIndex < characters.count, characters[patternIndex] == "*" {
                starIndex = patternIndex
                starTextIndex = textIndex
                patternIndex += 1
            } else if let star = starIndex {
                patternIndex = star + 1
                starTextIndex += 1
                textIndex = starTextIndex
            } else {
                return false
            }
        }
        while patternIndex < characters.count, characters[patternIndex] == "*" { patternIndex += 1 }
        return patternIndex == characters.count
    }
}

/// Replaces the values of sensitive fields with `"[redacted]"`, recursively, and scrubs text
/// (error messages, text mirrors) of values it removed or of `key: value` pairs it recognises.
///
/// Redaction runs on results after the tool produced them, so the tool's own projection can't
/// get around it.
public struct Redactor: Sendable, Hashable {
    public static let placeholder = "[redacted]"
    /// Field names that commonly hold secrets.
    public static let commonSecretPatterns = [
        "*password*", "*passwd*", "*secret*", "*token*", "*apikey*", "*api_key*", "ssn", "*card*number*",
    ]
    /// A redactor that changes nothing.
    public static let none = Redactor(patterns: [String]())
    /// Scrubbing replaces removed values only when they are at least this long, so tiny values
    /// like `1` don't wipe out unrelated text.
    public static let minimumScrubLength = 3

    public let patterns: [FieldPattern]

    public init(patterns: [String]) {
        self.patterns = patterns.filter { !$0.isEmpty }.map(FieldPattern.init)
    }

    public var isEmpty: Bool { patterns.isEmpty }

    /// Whether values under `field` are redacted.
    public func redacts(field: String) -> Bool {
        patterns.contains { $0.matches(field) }
    }

    /// Whether values under a dotted path (`identity.ssn`) are redacted: whether any part of it is.
    public func redacts(path: String) -> Bool {
        path.split(separator: ".").contains { redacts(field: String($0)) }
    }

    /// `value` with sensitive fields replaced.
    public func redact(_ value: JSONValue) -> JSONValue {
        redactCollecting(value).value
    }

    /// `value` with sensitive fields replaced, plus the textual forms of every scalar removed
    /// (so text that echoes them can be scrubbed too).
    ///
    /// `schema` is the shape the value was declared with (a tool's output schema). The members it names are the tool's
    /// own vocabulary rather than data, so their names aren't matched against the patterns; what they hold still is.
    /// Members it leaves open (documents, records without declared members) are matched as usual. Otherwise a pattern
    /// meant for document fields (`*limit*`, `*connection*`) turned a typed member into "[redacted]", and a client
    /// that checks the schema dropped the whole result.
    public func redactCollecting(_ value: JSONValue, schema: JSONSchema? = nil) -> (
        value: JSONValue, removed: Set<String>
    ) {
        var removed: Set<String> = []
        let redacted = redact(value, schema: schema, removed: &removed)
        return (redacted, removed)
    }

    private func redact(_ value: JSONValue, schema: JSONSchema?, removed: inout Set<String>) -> JSONValue {
        guard !patterns.isEmpty else { return value }
        switch value {
        case .object(let object):
            var result: [String: JSONValue] = [:]
            for (key, child) in object {
                if let declared = schema?.properties[key] {
                    result[key] = redact(child, schema: declared, removed: &removed)
                } else if redacts(field: key) {
                    Self.collectScalars(child, into: &removed)
                    result[key] = .string(Self.placeholder)
                } else {
                    result[key] = redact(child, schema: nil, removed: &removed)
                }
            }
            return .object(result)
        case .array(let array):
            return .array(array.map { redact($0, schema: schema?.items, removed: &removed) })
        default:
            return value
        }
    }

    private static func collectScalars(_ value: JSONValue, into removed: inout Set<String>) {
        switch value {
        case .string(let string): removed.insert(string)
        case .int(let int): removed.insert(String(int))
        case .double(let double): removed.insert(String(double))
        case .array(let array): array.forEach { collectScalars($0, into: &removed) }
        case .object(let object): object.values.forEach { collectScalars($0, into: &removed) }
        case .bool, .null: break
        }
    }

    // `key: value`, `"key": "value"` and `key=value`, the shapes error messages echo values in.
    // Built from a constant pattern that is known to compile. Linear in the text's length, which a peer controls: a
    // key starts only where no key character comes before it, and nothing matched is given back, so a long run of
    // key characters is read once rather than once per position.
    private static let pairExpression: NSRegularExpression? = try? NSRegularExpression(
        pattern:
            #"(["']?)(?<![A-Za-z0-9_$.\-])([A-Za-z0-9_$.\-]++)\1(\s*[:=]\s*)("#
            + #""(?:[^"\\]|\\.)*+"|'(?:[^'\\]|\\.)*+'|[^\s,;}\])]++)"#)

    /// `text` with `removedValues` and the values of recognised sensitive `key: value` pairs
    /// replaced by the placeholder.
    public func scrub(_ text: String, removing removedValues: Set<String> = []) -> String {
        var result = text
        if !patterns.isEmpty, let expression = Self.pairExpression {
            let source = result as NSString
            let matches = expression.matches(in: result, range: NSRange(location: 0, length: source.length))
            let mutable = NSMutableString(string: result)
            for match in matches.reversed() {
                let key = source.substring(with: match.range(at: 2))
                guard redacts(path: key) else { continue }
                mutable.replaceCharacters(in: match.range(at: 4), with: "\"\(Self.placeholder)\"")
            }
            result = mutable as String
        }
        for value in removedValues.sorted(by: { $0.count > $1.count }) where value.count >= Self.minimumScrubLength {
            result = result.replacingOccurrences(of: value, with: Self.placeholder)
        }
        return result
    }

    /// A tool result with its structured content redacted and its text regenerated (when it
    /// mirrors the structured content) or scrubbed. `schema` is the tool's output schema (see `redactCollecting`).
    public func redact(_ result: ToolResult, schema: JSONSchema? = nil) -> ToolResult {
        guard !patterns.isEmpty else { return result }
        var result = result
        var removed: Set<String> = []
        if let structured = result.structuredContent {
            let redacted = redactCollecting(structured, schema: schema)
            removed = redacted.removed
            // Error payloads echo messages, which may carry values in free text.
            result.structuredContent = result.isError ? scrubLeaves(redacted.value, removing: removed) : redacted.value
        }
        if result.textMirrorsStructuredContent {
            result.refreshTextMirror()
        } else {
            result.content = result.content.map { .text(scrub($0.text, removing: removed)) }
        }
        result.errorMessage = result.errorMessage.map { scrub($0, removing: removed) }
        return result
    }

    private func scrubLeaves(_ value: JSONValue, removing removed: Set<String>) -> JSONValue {
        switch value {
        case .string(let string): .string(scrub(string, removing: removed))
        case .array(let array): .array(array.map { scrubLeaves($0, removing: removed) })
        case .object(let object): .object(object.mapValues { scrubLeaves($0, removing: removed) })
        default: value
        }
    }
}
