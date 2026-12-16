import BSONCore
import BisonDomain
import MongoCore

/// How selected documents are copied (DOC-06).
public enum DocumentCopyFormat: String, CaseIterable, Sendable, Hashable {
    /// Relaxed Extended JSON: readable, but not type-exact (an Int64 that fits in 32 bits reads back as Int32).
    /// Use `ejson` when the copy must round-trip.
    case json
    /// Canonical Extended JSON: every type explicit.
    case ejson
    /// mongosh syntax: `ObjectId("…")`, `NumberLong("…")`, …
    case shell
    /// Tab-separated values: one row per document, columns from the union of top-level keys (`_id` first).
    case tsv

    public var title: String {
        switch self {
        case .json: String(localized: "common.json", defaultValue: "JSON")
        case .ejson:
            String(localized: "documentCopyFormat.extendedJsonCanonical", defaultValue: "Extended JSON (Canonical)")
        case .shell: String(localized: "documentCopyFormat.shellSyntax", defaultValue: "Shell Syntax")
        case .tsv: String(localized: "documentCopyFormat.tabSeparatedValues", defaultValue: "Tab-Separated Values")
        }
    }

    public func render(_ documents: [BSONDocument]) -> String {
        guard !documents.isEmpty else { return "" }
        switch self {
        case .json, .ejson:
            let mode: ExtendedJSON.Mode = self == .json ? .relaxed : .canonical
            let rendered = documents.map { ExtendedJSON.string($0, mode: mode) }
            return rendered.count == 1 ? rendered[0] : "[\n" + rendered.joined(separator: ",\n") + "\n]"
        case .shell:
            let rendered = documents.map { ShellSyntax.render($0) }
            return rendered.count == 1 ? rendered[0] : "[\n" + rendered.joined(separator: ",\n") + "\n]"
        case .tsv:
            return Self.tsv(documents)
        }
    }

    static func tsv(_ documents: [BSONDocument]) -> String {
        var columns: [String] = []
        var seen = Set<String>()
        for document in documents {
            for key in document.keys where seen.insert(key).inserted { columns.append(key) }
        }
        if let id = columns.firstIndex(of: "_id"), id != 0 { columns.insert(columns.remove(at: id), at: 0) }
        // Pasted into a spreadsheet, text that starts like a formula would run: defused as in CSV export.
        let header = columns.map { cell(CSVFlattener.defused($0)) }.joined(separator: "\t")
        let rows = documents.map { document in
            columns.map { key in
                guard let value = document[key] else { return "" }
                if case .string(let text) = value { return cell(CSVFlattener.defused(text)) }
                return cell(ShellSyntax.render(value, style: .compact))
            }
            .joined(separator: "\t")
        }
        return ([header] + rows).joined(separator: "\n")
    }

    /// Tabs and line breaks would break the table: they're written as spaces.
    private static func cell(_ text: String) -> String {
        text.map { $0 == "\t" || $0.isNewline ? " " : String($0) }.joined()
    }
}

/// Extended JSON text for the UI layer (which never imports MongoCore directly).
public enum EJSONText {
    public static func string(_ document: BSONDocument, canonical: Bool = false) -> String {
        ExtendedJSON.string(document, mode: canonical ? .canonical : .relaxed)
    }

    /// One value on its own, e.g. `{ "$oid" : "…" }` or `42`.
    public static func string(_ value: BSONValue, canonical: Bool = false) -> String {
        if case .document(let document) = value { return string(document, canonical: canonical) }
        let wrapper: BSONDocument = ["v": value]
        let json = string(wrapper, canonical: canonical)  // `{ "v" : <value> }`
        guard let colon = json.firstIndex(of: ":") else { return json }
        return String(json[json.index(after: colon)...].dropLast()).trimmingCharacters(in: .whitespaces)
    }
}

extension EJSONText {
    /// Parses Extended JSON (canonical, relaxed or legacy) into a document, with a readable error.
    public static func document(from text: String) throws(ExtendedJSON.Failure) -> BSONDocument {
        try ExtendedJSON.document(from: text)
    }

    /// One document on several lines, a field per line (the raw editor's text). It parses back to the same document.
    public static func indentedString(_ document: BSONDocument, canonical: Bool = false) -> String {
        ExtendedJSON.indentedString(document, mode: canonical ? .canonical : .relaxed)
    }

    /// Why `text` didn't parse, for people: syntax errors say where, by line and column.
    /// Where in `text` (UTF-16, as text views count) the parse stopped: the unexpected character, or the end when the
    /// text ends too soon; nil when the failure has no position.
    public static func errorOffset(of failure: ExtendedJSON.Failure, in text: String) -> Int? {
        switch failure.syntax {
        case .unexpected(let offset, _)?:
            let utf8 = text.utf8
            let index = utf8.index(utf8.startIndex, offsetBy: min(max(offset, 0), utf8.count))
            return text.utf16.distance(from: text.utf16.startIndex, to: index)
        case .incomplete?:
            return text.utf16.count
        case nil:
            return nil
        }
    }

    public static func explanation(of failure: ExtendedJSON.Failure, in text: String) -> String {
        switch failure.syntax {
        case nil:
            return failure.message
        case .incomplete?:
            return String(
                localized: "ejsonText.endsTooSoon",
                defaultValue: "The text ends before the document does. Is a closing bracket or quote missing?")
        case .unexpected(let offset, let reason)?:
            let place = TextPlace(utf8Offset: offset, in: text)
            let line = place.line
            let column = place.column
            switch reason {
            case "TRAILING_COMMA":
                return String(
                    localized: "ejsonText.trailingComma",
                    defaultValue: "Line \(line), column \(column): there's a comma with nothing after it.")
            case "VALUE_EXPECTED":
                return String(
                    localized: "ejsonText.valueMissing",
                    defaultValue: "Line \(line), column \(column): a value is missing.")
            case "SPECIAL_EXPECTED":
                return String(
                    localized: "ejsonText.expectedValue",
                    defaultValue:
                        "Line \(line), column \(column): expected a value: text in double quotes, a number, true, false or null."
                )
            default:
                guard let found = place.character else {
                    return String(
                        localized: "ejsonText.notJSONHere",
                        defaultValue: "Line \(line), column \(column): the text isn't valid JSON here.")
                }
                let character = String(found)
                return String(
                    localized: "ejsonText.unexpected",
                    defaultValue: "Line \(line), column \(column): unexpected “\(character)”.")
            }
        }
    }
}

/// A place in a text given as a UTF-8 byte offset (as parsers report it), as people count: 1-based line and column
/// (in characters), and the visible character there.
struct TextPlace: Equatable {
    var line = 1
    var column = 1
    /// Nil at the end of the text or on whitespace.
    var character: Character?

    init(line: Int, column: Int, character: Character?) {
        self.line = line
        self.column = column
        self.character = character
    }

    init(utf8Offset offset: Int, in text: String) {
        let bytes = Array(text.utf8)
        let offset = min(max(offset, 0), bytes.count)
        var lineStart = 0
        var index = 0
        while index < offset {
            switch bytes[index] {
            case UInt8(ascii: "\n"):
                line += 1
                lineStart = index + 1
            case UInt8(ascii: "\r"):
                // "\r\n" is one line break.
                if index + 1 < bytes.count, bytes[index + 1] == UInt8(ascii: "\n") { index += 1 }
                line += 1
                lineStart = index + 1
            default: break
            }
            index += 1
        }
        column = String(decoding: bytes[min(lineStart, offset)..<offset], as: UTF8.self).count + 1
        let found = String(decoding: bytes[offset..<min(offset + 16, bytes.count)], as: UTF8.self).first
        character = found.flatMap { $0.isWhitespace || $0.isNewline ? nil : $0 }
    }
}
