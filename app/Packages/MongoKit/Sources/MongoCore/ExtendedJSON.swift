import BSONCore
import CMongo
import Foundation

/// MongoDB Extended JSON v2 through libbson, which implements the spec exactly (every type, every edge case).
public enum ExtendedJSON {
    public enum Mode: Sendable, Hashable, CaseIterable {
        /// Type-preserving: `{"$numberLong": "1"}`, `{"$date": {"$numberLong": …}}`.
        case canonical
        /// Readable: plain numbers where JSON can hold them exactly, ISO dates; still round-trips every type.
        case relaxed

        var libbson: bson_json_mode_t {
            switch self {
            case .canonical: BSON_JSON_MODE_CANONICAL
            case .relaxed: BSON_JSON_MODE_RELAXED
            }
        }
    }

    public struct Failure: Error, Sendable, Hashable, CustomStringConvertible {
        /// Where the text stops being JSON.
        public enum Syntax: Sendable, Hashable {
            /// At a UTF-8 byte offset into the text; `reason` is the parser's name for it (`VALUE_EXPECTED`,
            /// `TRAILING_COMMA`, `STRAY_TOKEN`, …).
            case unexpected(offset: Int, reason: String)
            /// The text ends before the object does.
            case incomplete
        }

        /// What's wrong, in the parser's words (English) or Bison's (in the user's language).
        public var message: String
        /// `message` in English, for agents (MCP text stays English, QA review D10).
        public var englishMessage: String
        /// Set for syntax errors; nil when the JSON is well formed but isn't valid Extended JSON
        /// (`{"$oid": "zz"}`), or isn't an object.
        public var syntax: Syntax?
        public var description: String { message }

        init(message: String, english: String? = nil, syntax: Syntax? = nil) {
            self.message = message
            self.englishMessage = english ?? message
            self.syntax = syntax
        }

        /// libbson's error, with the position its JSON parser reports (`Got parse error at "x", position 15:
        /// "SPECIAL_EXPECTED"`).
        init(_ error: bson_error_t) {
            let message = MongoError(error).message
            self.init(message: message, syntax: Self.syntax(in: message))
        }

        static func syntax(in message: String) -> Syntax? {
            if message == "Incomplete JSON" { return .incomplete }
            guard message.hasPrefix("Got parse error at "),
                let marker = message.range(of: ", position ", options: .backwards)
            else { return nil }
            let rest = message[marker.upperBound...]
            guard let colon = rest.firstIndex(of: ":"), let offset = Int(rest[..<colon]), offset >= 0 else {
                return nil
            }
            let reason = rest[rest.index(after: colon)...].filter { $0.isLetter || $0 == "_" }
            return .unexpected(offset: offset, reason: String(reason))
        }
    }

    /// One document as a single line of EJSON. Doubles are in their shortest round-trip form (0.1, not libbson's
    /// 0.10000000000000000555). `maxLength` (UTF-8 bytes) truncates for previews, at a character boundary; a
    /// truncated text isn't valid JSON.
    public static func string(_ document: BSONDocument, mode: Mode = .relaxed, maxLength: Int? = nil) -> String {
        let text = bytes(document, mode: mode)
        return String(decoding: maxLength.map { truncated(text, to: $0) } ?? text, as: UTF8.self)
    }

    /// One document as EJSON on several lines, for reading and editing: a field per line, and nested objects and
    /// arrays on one line when they fit (see `JSONLayout`). It parses back to exactly the same document.
    public static func indentedString(_ document: BSONDocument, mode: Mode = .relaxed) -> String {
        String(decoding: JSONLayout.indented(bytes(document, mode: mode)), as: UTF8.self)
    }

    private static func bytes(_ document: BSONDocument, mode: Mode) -> [UInt8] {
        _ = MongoRuntime.initialize
        guard let opts = bson_json_opts_new(mode.libbson, Int32(BSON_MAX_LEN_UNLIMITED)) else {
            return Array("{}".utf8)
        }
        defer { bson_json_opts_destroy(opts) }
        let text = document.withBSON { bson -> [UInt8] in
            var length = 0
            guard let json = bson_as_json_with_opts(bson, &length, opts) else { return Array("{}".utf8) }
            defer { bson_free(json) }
            return Array(UnsafeRawBufferPointer(start: json, count: length))
        }
        return ShortestDoubles(text, mode: mode).rewrite(.document(document))
    }

    /// An array document (keys "0", "1", …) as a JSON array, e.g. a pipeline.
    public static func arrayString(_ array: BSONDocument, mode: Mode = .relaxed) -> String {
        _ = MongoRuntime.initialize
        let text = array.withBSON { bson -> [UInt8] in
            var length = 0
            let json =
                switch mode {
                case .canonical: bson_array_as_canonical_extended_json(bson, &length)
                case .relaxed: bson_array_as_relaxed_extended_json(bson, &length)
                }
            guard let json else { return Array("[]".utf8) }
            defer { bson_free(json) }
            return Array(UnsafeRawBufferPointer(start: json, count: length))
        }
        return String(decoding: ShortestDoubles(text, mode: mode).rewrite(.array(array)), as: UTF8.self)
    }

    /// The first `maxLength` bytes, backing up to the start of a UTF-8 sequence rather than splitting one.
    private static func truncated(_ text: [UInt8], to maxLength: Int) -> [UInt8] {
        guard maxLength < text.count else { return text }
        var end = max(maxLength, 0)
        while end > 0, text[end] & 0b1100_0000 == 0b1000_0000 { end -= 1 }
        return Array(text[..<end])
    }

    /// Parses one EJSON object (canonical, relaxed or legacy forms are all accepted).
    public static func document(from json: String) throws(Failure) -> BSONDocument {
        _ = MongoRuntime.initialize
        var error = bson_error_t()
        let bytes = Array(json.utf8)
        let parsed = bytes.withUnsafeBufferPointer { bson_new_from_json($0.baseAddress, $0.count, &error) }
        guard let parsed else { throw Failure(error) }
        defer { bson_destroy(parsed) }
        // libbson reads a top-level array as a document keyed "0", "1", …: `[1]` would become `{"0": 1}`.
        guard bytes.first(where: { !JSONLayout.isWhitespace($0) }) == UInt8(ascii: "{") else {
            throw Failure(
                message: String(
                    localized: "extendedJSON.expectedObject", defaultValue: "Expected a JSON object, between { and }."),
                english: "Expected a JSON object, between { and }.")
        }
        // bson_new_from_json reads the first object and ignores a second one after it: `{"a":1} {"b":2}` would
        // silently save only `{a: 1}`. Anything but whitespace after the object is refused.
        guard try objectCount(bytes) == 1 else {
            throw Failure(
                message: String(
                    localized: "extendedJSON.moreAfterObject",
                    defaultValue: "Expected one JSON object; there's more after it."),
                english: "Expected one JSON object; there's more after it.")
        }
        do {
            return try BSONDocument(copying: UnsafePointer(parsed))
        } catch {
            throw Failure(message: String(describing: error))
        }
    }

    /// How many top-level objects `bytes` holds (reading at most two).
    private static func objectCount(_ bytes: [UInt8]) throws(Failure) -> Int {
        guard let reader = bson_json_data_reader_new(true, max(bytes.count, 1)) else {
            throw Failure(
                message: String(localized: "extendedJSON.outOfMemory", defaultValue: "Out of memory"),
                english: "Out of memory")
        }
        defer { bson_json_reader_destroy(reader) }
        bytes.withUnsafeBufferPointer { bson_json_data_reader_ingest(reader, $0.baseAddress, $0.count) }
        var count = 0
        var document = bson_t()
        var error = bson_error_t()
        while count < 2 {
            bson_init(&document)
            defer { bson_destroy(&document) }
            let status = bson_json_reader_read(reader, &document, &error)
            if status < 0 { throw Failure(error) }
            if status == 0 { break }
            count += 1
        }
        return count
    }

    /// Parses an EJSON array (`[{…}, …]`) into its elements, e.g. a pipeline or a JSON-array file.
    public static func array(from json: String) throws(Failure) -> [BSONValue] {
        // libbson only parses top-level objects, so wrap the array in one.
        let wrapped = try document(from: "{\"a\": \(json)\n}")
        guard wrapped.count == 1, case .array(let values)? = wrapped["a"] else {
            throw Failure(
                message: String(localized: "extendedJSON.expectedArray", defaultValue: "Expected a JSON array."),
                english: "Expected a JSON array.")
        }
        return values.values
    }
}

/// Rewrites the doubles in libbson's EJSON text, which prints them with `%.20g`, in Swift's shortest round-trip form
/// (libbson reads either back to the same bits). It walks the document and the text together, so only real doubles
/// change: a string that looks like a number, or a field named "$numberDouble", stays as it is. Text that doesn't
/// line up with the document (it always should) comes back unchanged.
struct ShortestDoubles {
    private struct Mismatch: Error {}

    private let text: [UInt8]
    private let mode: ExtendedJSON.Mode
    private var position = 0
    private var output: [UInt8] = []
    /// Everything before this has been copied to `output`.
    private var copied = 0

    init(_ text: [UInt8], mode: ExtendedJSON.Mode) {
        self.text = text
        self.mode = mode
        output.reserveCapacity(text.count)
    }

    consuming func rewrite(_ root: BSONValue) -> [UInt8] {
        do throws(Mismatch) {
            try value(root)
        } catch {
            return text
        }
        output += text[copied...]
        return output
    }

    private mutating func value(_ value: BSONValue) throws(Mismatch) {
        skipWhitespace()
        switch value {
        case .double(let double) where double.isFinite:
            let shortest = Array(double.description.utf8)
            switch mode {
            case .relaxed: try replaceNumber(with: shortest)
            case .canonical:  // { "$numberDouble" : "…" }
                try expect(UInt8(ascii: "{"))
                try skipKey()
                try replaceString(with: shortest)
                try expect(UInt8(ascii: "}"))
            }
        case .document(let document): try container(document, keyed: true)
        case .array(let array): try container(array, keyed: false)
        case .codeWithScope(_, let scope):  // { "$code" : "…", "$scope" : { … } }
            try expect(UInt8(ascii: "{"))
            try skipKey()
            try skipValue()
            try expect(UInt8(ascii: ","))
            try skipKey()
            try self.value(.document(scope))
            try expect(UInt8(ascii: "}"))
        default:
            try skipValue()
        }
    }

    /// `{ "key" : value, … }` or `[ value, … ]`, element by element.
    private mutating func container(_ document: BSONDocument, keyed: Bool) throws(Mismatch) {
        try expect(keyed ? UInt8(ascii: "{") : UInt8(ascii: "["))
        var first = true
        for element in document {
            if !first { try expect(UInt8(ascii: ",")) }
            first = false
            if keyed { try skipKey() }
            try value(element.value)
        }
        try expect(keyed ? UInt8(ascii: "}") : UInt8(ascii: "]"))
    }

    private mutating func skipKey() throws(Mismatch) {
        skipWhitespace()
        position = try endOfString(at: position)
        try expect(UInt8(ascii: ":"))
    }

    /// Any JSON value: a string, number, literal, object or array.
    private mutating func skipValue() throws(Mismatch) {
        skipWhitespace()
        guard position < text.count else { throw Mismatch() }
        switch text[position] {
        case UInt8(ascii: "\""):
            position = try endOfString(at: position)
        case UInt8(ascii: "{"), UInt8(ascii: "["):
            var depth = 0
            repeat {
                guard position < text.count else { throw Mismatch() }
                switch text[position] {
                case UInt8(ascii: "\""): position = try endOfString(at: position) - 1
                case UInt8(ascii: "{"), UInt8(ascii: "["): depth += 1
                case UInt8(ascii: "}"), UInt8(ascii: "]"): depth -= 1
                default: break
                }
                position += 1
            } while depth > 0
        default:
            let end = endOfScalar(at: position)
            guard end > position else { throw Mismatch() }
            position = end
        }
    }

    private mutating func replaceNumber(with replacement: [UInt8]) throws(Mismatch) {
        let end = endOfScalar(at: position)
        guard end > position, text[position] == UInt8(ascii: "-") || (0x30...0x39).contains(text[position]) else {
            throw Mismatch()
        }
        replace(position..<end, with: replacement)
        position = end
    }

    /// Replaces a string token's contents, keeping its quotes.
    private mutating func replaceString(with replacement: [UInt8]) throws(Mismatch) {
        skipWhitespace()
        let end = try endOfString(at: position)
        replace(position + 1..<end - 1, with: replacement)
        position = end
    }

    private mutating func replace(_ range: Range<Int>, with replacement: [UInt8]) {
        output += text[copied..<range.lowerBound]
        output += replacement
        copied = range.upperBound
    }

    private mutating func expect(_ byte: UInt8) throws(Mismatch) {
        skipWhitespace()
        guard position < text.count, text[position] == byte else { throw Mismatch() }
        position += 1
    }

    private mutating func skipWhitespace() {
        while position < text.count, Self.isWhitespace(text[position]) { position += 1 }
    }

    private static func isWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x0A || byte == 0x0D || byte == 0x09
    }

    /// Just past the closing quote of the string token starting at `start`.
    private func endOfString(at start: Int) throws(Mismatch) -> Int {
        guard start < text.count, text[start] == UInt8(ascii: "\"") else { throw Mismatch() }
        var index = start + 1
        while index < text.count {
            switch text[index] {
            case UInt8(ascii: "\\"): index += 2
            case UInt8(ascii: "\""): return index + 1
            default: index += 1
            }
        }
        throw Mismatch()
    }

    /// The end of a number or a literal (`true`, `false`, `null`).
    private func endOfScalar(at start: Int) -> Int {
        var index = start
        while index < text.count, text[index] != UInt8(ascii: ","), text[index] != UInt8(ascii: "}"),
            text[index] != UInt8(ascii: "]"), !Self.isWhitespace(text[index])
        {
            index += 1
        }
        return index
    }
}

/// Streams documents from a file of concatenated or newline-delimited EJSON objects (NDJSON).
///
/// Blocking file I/O: iterate it off the main thread (e.g. inside `DedicatedThread.run`).
public final class ExtendedJSONFileReader {
    private let reader: OpaquePointer
    private let document = ReplyStorage()
    /// Number of documents read so far (the 1-based index of the last one returned).
    public private(set) var count = 0

    public init(url: URL) throws(ExtendedJSON.Failure) {
        _ = MongoRuntime.initialize
        var error = bson_error_t()
        guard let reader = bson_json_reader_new_from_file(url.path, &error) else {
            throw ExtendedJSON.Failure(message: MongoError(error).message)
        }
        self.reader = reader
    }

    deinit { bson_json_reader_destroy(reader) }

    /// The next document, or nil at the end of the file.
    public func next() throws(ExtendedJSON.Failure) -> BSONDocument? {
        var error = bson_error_t()
        bson_reinit(document.pointer)
        switch bson_json_reader_read(reader, document.pointer, &error) {
        case 1:
            count += 1
            do {
                return try BSONDocument(copying: UnsafePointer(document.pointer))
            } catch {
                throw ExtendedJSON.Failure(message: String(describing: error))
            }
        case 0:
            return nil
        default:
            throw ExtendedJSON.Failure(
                message: "Document \(count + 1): \(MongoError(error).message)")
        }
    }
}
