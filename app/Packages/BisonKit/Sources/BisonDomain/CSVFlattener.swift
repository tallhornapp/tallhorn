import BSONCore
import Foundation

/// Turns documents into RFC 4180 CSV rows for export (IO-01): one row per document, one column per dotted path.
///
/// Scalars are written as exact text: integers with every digit, Decimal128 in its canonical form, doubles in
/// their shortest round-trip form, dates as ISO-8601 UTC with milliseconds, ObjectIds as hex and binary as
/// base64. Arrays, sub-documents and the rarer BSON types (regex, timestamp, MinKey, …) are written as relaxed
/// Extended JSON produced by `renderJSON`. That closure is supplied by the caller (the feature layer passes
/// libbson's EJSON writer) so CSV cells hold exactly the JSON the other export formats and a later import use,
/// without a second, hand-written EJSON implementation in the domain layer.
public struct CSVFlattener: Sendable {
    /// Relaxed Extended JSON for a single value (an array, document or exotic scalar).
    public typealias JSONRenderer = @Sendable (BSONValue) -> String

    /// Dotted paths, e.g. `["_id", "name", "address.city"]`. Arrays are never expanded: `tags` is one column.
    public var columns: [String]
    public var includesHeader: Bool
    public var renderJSON: JSONRenderer
    /// Prefix text cells and header names that a spreadsheet would run as a formula (`=`, `+`, `-`, `@`, tab, CR)
    /// with `'`. Documents are untrusted: `=HYPERLINK(…)` in a field must not become a live formula.
    public var defusesFormulas: Bool

    /// Lines end with CRLF, as RFC 4180 specifies.
    public static let lineEnding = "\r\n"

    public init(
        columns: [String], includesHeader: Bool = true, defusesFormulas: Bool = true,
        renderJSON: @escaping JSONRenderer
    ) {
        self.columns = columns
        self.includesHeader = includesHeader
        self.defusesFormulas = defusesFormulas
        self.renderJSON = renderJSON
    }

    /// `text` with a leading `'` when a spreadsheet would treat it as a formula.
    public static func defused(_ text: String) -> String {
        guard let first = text.unicodeScalars.first, "=+-@\t\r".unicodeScalars.contains(first) else { return text }
        return "'" + text
    }

    /// The header line (with its line ending), or an empty string when there's no header.
    public var header: String {
        guard includesHeader else { return "" }
        return columns.map { Self.field(defusesFormulas ? Self.defused($0) : $0) }.joined(separator: ",")
            + Self.lineEnding
    }

    /// One CSV line (with its line ending) per document.
    public func rows(_ documents: [BSONDocument]) -> String {
        var output = ""
        for document in documents {
            output += row(document)
            output += Self.lineEnding
        }
        return output
    }

    /// One CSV line without its line ending. Missing fields and nulls are empty cells.
    public func row(_ document: BSONDocument) -> String {
        columns.map { path in
            guard let value = Self.value(at: path, in: document) else { return "" }
            switch value {
            case .string, .symbol, .code:
                return Self.field(defusesFormulas ? Self.defused(cell(value)) : cell(value))
            default:
                return Self.field(cell(value))
            }
        }
        .joined(separator: ",")
    }

    /// The unquoted text of one cell.
    public func cell(_ value: BSONValue) -> String {
        switch value {
        case .string(let text), .symbol(let text), .code(let text): text
        case .int32(let number): String(number)
        case .int64(let number): String(number)
        case .double(let number): Self.double(number)
        case .decimal128(let number): number.description
        case .bool(let flag): flag ? "true" : "false"
        case .null, .undefined: ""
        case .objectId(let id): id.hex
        case .date(let ms): Self.date(ms)
        case .binary(let binary): Data(binary.data).base64EncodedString()
        case .document, .array, .regex, .timestamp, .dbPointer, .codeWithScope, .minKey, .maxKey: renderJSON(value)
        }
    }

    /// Quotes a field when it contains a comma, a double quote, CR or LF, doubling any inner quotes (RFC 4180 §2).
    public static func field(_ text: String) -> String {
        let needsQuotes = text.utf8.contains { $0 == UInt8(ascii: ",") || $0 == 0x22 || $0 == 0x0D || $0 == 0x0A }
        guard needsQuotes else { return text }
        return "\"" + text.replacing("\"", with: "\"\"") + "\""
    }

    /// Shortest text that parses back to the same double (Swift's `description`); non-finite values by name.
    static func double(_ number: Double) -> String {
        if number.isNaN { return "NaN" }
        if number.isInfinite { return number < 0 ? "-Infinity" : "Infinity" }
        return number.description
    }

    /// ISO-8601 UTC with milliseconds for years 0000–9999; epoch milliseconds otherwise, so nothing is lost.
    static func date(_ ms: Int64) -> String {
        DateText.representable.contains(ms) ? ShellSyntax.isoString(ms) : String(ms)
    }

    /// A column path from key components. A key that itself contains `.` (or `\`) is escaped with `\`, so
    /// `{"a.b": 1}` and `{"a": {"b": 2}}` are different columns and neither is lost.
    public static func path(_ components: [String]) -> String {
        components.map { $0.replacing("\\", with: "\\\\").replacing(".", with: "\\.") }.joined(separator: ".")
    }

    /// The key components of a column path (the inverse of `path(_:)`).
    public static func components(of path: String) -> [String] {
        var components: [String] = []
        var current = ""
        var escaping = false
        for character in path {
            if escaping {
                current.append(character)
                escaping = false
            } else if character == "\\" {
                escaping = true
            } else if character == "." {
                components.append(current)
                current = ""
            } else {
                current.append(character)
            }
        }
        components.append(current)
        return components
    }

    /// Follows a column path through sub-documents only: arrays are leaves, so `tags.0` never matches.
    static func value(at path: String, in document: BSONDocument) -> BSONValue? {
        var current = document
        let components = Self.components(of: path)
        for (index, component) in components.enumerated() {
            guard let value = current[component] else { return nil }
            if index == components.count - 1 { return value }
            guard case .document(let child) = value else { return nil }
            current = child
        }
        return nil
    }

    /// The union of leaf paths across `documents`, in first-seen order with `_id` (and its sub-paths) first.
    /// Sub-documents are flattened with dots; arrays and empty sub-documents are leaves. Stops adding new
    /// columns at `limit` so a pathological sample can't produce an unusable file.
    public static func discoverColumns(in documents: [BSONDocument], limit: Int = 1_000) -> [String] {
        var columns: [String] = []
        var seen = Set<String>()
        func visit(_ document: BSONDocument, prefix: [String]) {
            for element in document {
                guard columns.count < limit else { return }
                let components = prefix + [element.key]
                let path = Self.path(components)
                if case .document(let child) = element.value, !child.isEmpty {
                    visit(child, prefix: components)
                } else if seen.insert(path).inserted {
                    columns.append(path)
                }
            }
        }
        for document in documents { visit(document, prefix: []) }
        let id = columns.filter { $0 == "_id" || $0.hasPrefix("_id.") }
        return id + columns.filter { $0 != "_id" && !$0.hasPrefix("_id.") }
    }
}
