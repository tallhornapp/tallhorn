import Foundation

/// Parses mongosh / Compass query-bar text into exact BSON, without a JavaScript engine.
///
/// Accepts JSON plus the relaxed JS object-literal syntax people type into query bars: unquoted and
/// `$`-prefixed keys, dotted unquoted keys (`a.b.0: 1`), single- or double-quoted strings with JS escapes,
/// trailing commas, `//` and `/* */` comments, regex literals, hex/octal/binary numbers, `Infinity`/`NaN`,
/// and the shell's BSON constructors (`ObjectId("…")`, `ISODate("…")`, `NumberLong("…")`, …, with or
/// without `new`). Canonical/relaxed Extended JSON wrappers (`{ "$oid": "…" }`) become typed values.
///
/// Number typing (exact, never routed through a lossy conversion):
/// - An integer literal that fits int32 is an **int32**; one that fits int64 is an **int64**; a larger one
///   is a **double**. (mongosh stores every non-int32 number as a double, silently losing precision past
///   2⁵³; Bison keeps such integers exact. Server comparisons are numeric, so filters behave the same.)
/// - A literal with a fraction or exponent (`1.0`, `1e3`), `-0`, `Infinity` and `NaN` are **doubles**.
///   (mongosh would store `1.0` as int32; here what you type is what you get.)
/// - `123n` (a JS BigInt) is an **int64**, as in mongosh.
///
/// Other decisions: duplicate keys keep the **last** value at the **first** key's position (JS semantics);
/// `ObjectId()`, `UUID()`, `new Date()` and `ISODate()` without arguments generate values through
/// `Options` (Compass and mongosh generate them too); dates without a UTC offset are UTC; `Date(…)` without
/// `new` builds a date (not JS's string); `{ $regex: …, $options: … }` stays a query-operator document.
public struct ShellParser: Sendable {
    /// Sources of the values that constructors without arguments generate. Inject fixed ones in tests.
    public struct Options: Sendable {
        /// Milliseconds since the epoch for `new Date()` / `ISODate()`.
        public var now: @Sendable () -> Int64
        /// The id for `ObjectId()`.
        public var makeObjectId: @Sendable () -> ObjectId
        /// 16 bytes for `UUID()`.
        public var makeUUID: @Sendable () -> [UInt8]

        public init(
            now: @escaping @Sendable () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1000).rounded(.down)) },
            makeObjectId: @escaping @Sendable () -> ObjectId = { ObjectId.generate() },
            makeUUID: @escaping @Sendable () -> [UInt8] = { withUnsafeBytes(of: UUID().uuid) { Array($0) } }
        ) {
            self.now = now
            self.makeObjectId = makeObjectId
            self.makeUUID = makeUUID
        }
    }

    public var options: Options

    public init(options: Options = Options()) {
        self.options = options
    }

    /// Parses a document such as a filter, projection or sort. Empty or whitespace-only text (comments
    /// included) is the empty document.
    public func parseDocument(_ text: String) throws(ShellParseError) -> BSONDocument {
        var core = ShellParserCore(text, options: options)
        do throws(ShellParserCore.Failure) {
            try core.start()
            if core.current.kind == .end { return BSONDocument() }
            guard core.current.kind == .punctuation(0x7B) else {
                throw ShellParserCore.Failure(
                    String(
                        localized: "shellParser.expectedADocumentStartingWith",
                        defaultValue: "Expected a document starting with '{'"), core.current.range)
            }
            let value = try core.parseValue()
            try core.expectEnd()
            guard case .document(let document) = value.value else {
                throw ShellParserCore.Failure(
                    String(
                        localized: "shellParser.expectedADocumentStartingWith",
                        defaultValue: "Expected a document starting with '{'"), value.range)
            }
            return document
        } catch {
            throw core.error(error)
        }
    }

    /// Parses an array such as an aggregation pipeline or an `$in` list. Empty text is an empty array.
    public func parseArray(_ text: String) throws(ShellParseError) -> [BSONValue] {
        var core = ShellParserCore(text, options: options)
        do throws(ShellParserCore.Failure) {
            try core.start()
            if core.current.kind == .end { return [] }
            guard core.current.kind == .punctuation(0x5B) else {
                throw ShellParserCore.Failure(
                    String(
                        localized: "shellParser.expectedAnArrayStartingWith",
                        defaultValue: "Expected an array starting with '['"), core.current.range)
            }
            let value = try core.parseValue()
            try core.expectEnd()
            guard case .array(let array) = value.value else {
                throw ShellParserCore.Failure(
                    String(
                        localized: "shellParser.expectedAnArrayStartingWith",
                        defaultValue: "Expected an array starting with '['"), value.range)
            }
            return array.values
        } catch {
            throw core.error(error)
        }
    }

    /// Parses any single value (`5`, `"x"`, `ObjectId("…")`, `{…}`, `[…]`).
    public func parseValue(_ text: String) throws(ShellParseError) -> BSONValue {
        var core = ShellParserCore(text, options: options)
        do throws(ShellParserCore.Failure) {
            try core.start()
            let value = try core.parseValue()
            try core.expectEnd()
            return value.value
        } catch {
            throw core.error(error)
        }
    }
}

/// The recursive-descent parser. One token of lookahead; comments are skipped.
struct ShellParserCore {
    struct Failure: Error {
        var message: String
        var range: Range<Int>

        init(_ message: String, _ range: Range<Int>) {
            self.message = message
            self.range = range
        }
    }

    /// A parsed value with its source range, and the literal text when it was a number (so
    /// `NumberDecimal(1.10)` keeps its exact digits).
    struct Parsed {
        var value: BSONValue
        var range: Range<Int>
        var decimalText: String?
    }

    var scanner: ShellScanner
    var current = RawToken(kind: .end, range: 0..<0)
    let options: ShellParser.Options
    var depth = 0

    init(_ text: String, options: ShellParser.Options) {
        scanner = ShellScanner(text)
        self.options = options
    }

    func error(_ failure: Failure) -> ShellParseError {
        ShellParseError(message: failure.message, range: failure.range, in: scanner.units)
    }

    mutating func start() throws(Failure) {
        try advance()
    }

    /// Moves to the next non-comment token, failing on malformed ones.
    mutating func advance() throws(Failure) {
        repeat { current = scanner.next() } while current.kind == .comment
        if let message = current.error {
            throw Failure(message, current.errorRange ?? current.range)
        }
    }

    /// The token after `current`, without consuming anything.
    func peek() -> RawToken {
        var copy = scanner
        var token: RawToken
        repeat { token = copy.next() } while token.kind == .comment
        return token
    }

    mutating func expectEnd() throws(Failure) {
        guard current.kind == .end else {
            throw Failure(
                String(
                    localized: "shellParser.unexpectedAfterTheValue",
                    defaultValue: "Unexpected \(describe(current)) after the value"), current.range)
        }
    }

    /// `message` is built only for an error: a localized lookup per key made parsing a large array several times
    /// slower (QA F-M11-5).
    mutating func expect(_ punctuation: UInt16, _ message: @autoclosure () -> String) throws(Failure) {
        guard current.kind == .punctuation(punctuation) else {
            throw Failure(message(), current.range)
        }
        try advance()
    }

    func describe(_ token: RawToken) -> String {
        switch token.kind {
        case .end: String(localized: "shellParser.token.endOfInput", defaultValue: "end of input")
        case .punctuation(let u): "'\(String(decoding: [u], as: UTF16.self))'"
        case .word: "'\(token.text)'"
        case .string: String(localized: "shellParser.token.aString", defaultValue: "string")
        case .number: String(localized: "shellParser.token.aNumber", defaultValue: "number")
        case .regex: String(localized: "shellParser.token.aRegularExpression", defaultValue: "regular expression")
        case .comment, .invalid: String(localized: "shellParser.token.text", defaultValue: "text")
        }
    }

    mutating func enter(_ range: Range<Int>) throws(Failure) {
        depth += 1
        guard depth <= BSONDocument.maxDepth else {
            throw Failure(
                String(
                    localized: "shellParser.nestingTooDeep",
                    defaultValue: "Nesting is too deep (the limit is \(BSONDocument.maxDepth) levels)"), range)
        }
    }

    // MARK: Values

    /// A container being filled. The parser keeps these on an explicit stack instead of recursing, so
    /// nesting depth can't exhaust a thread's stack (cooperative-pool threads have only 512 KB). Elements
    /// are appended in place on the stack, so long arrays stay linear.
    private struct Container {
        enum Kind {
            case object
            case array
            case call(name: String)
        }

        var kind: Kind
        var start: Int
        var elements: [(String, BSONValue)] = []
        var positions: [String: Int] = [:]
        /// The key whose value is being parsed (objects).
        var key = ""
        var values: [BSONValue] = []
        var arguments: [Parsed] = []
    }

    /// What starting a value produced: a finished value, or a newly opened container.
    private enum Start {
        case value(Parsed)
        case opened(Container)
    }

    mutating func parseValue() throws(Failure) -> Parsed {
        var stack: [Container] = []
        while true {
            var parsed: Parsed
            switch try startValue() {
            case .opened(let container):
                stack.append(container)
                continue
            case .value(let value):
                parsed = value
            }
            // Attach the value to its container; close every container that ends here.
            while !stack.isEmpty {
                guard let closed = try attach(parsed, to: &stack[stack.count - 1]) else { break }
                stack.removeLast()
                parsed = closed
            }
            if stack.isEmpty { return parsed }
        }
    }

    /// Adds `value` to `container`, then either closes it (returning the finished value) or positions on
    /// its next element (returning nil).
    private mutating func attach(_ value: Parsed, to container: inout Container) throws(Failure) -> Parsed? {
        let close: UInt16
        switch container.kind {
        case .object:
            if let existing = container.positions[container.key] {
                container.elements[existing].1 = value.value
            } else {
                container.positions[container.key] = container.elements.count
                container.elements.append((container.key, value.value))
            }
            if current.kind == .punctuation(0x2C) {
                try advance()
            } else if current.kind != .punctuation(0x7D) {
                let message =
                    current.kind == .end
                    ? String(localized: "shellParser.expectedClosingBrace", defaultValue: "Expected '}'")
                    : String(
                        localized: "shellParser.expectedCommaOrBrace", defaultValue: "Expected ',' or '}' after a value"
                    )
                throw Failure(message, current.range)
            }
            if current.kind == .punctuation(0x7D) { return try closeObject(start: container.start, container.elements) }
            container.key = try parseKey()
            return nil
        case .array:
            container.values.append(value.value)
            close = 0x5D
        case .call:
            container.arguments.append(value)
            close = 0x29
        }
        if current.kind == .punctuation(0x2C) {
            try advance()
        } else if current.kind != .punctuation(close) {
            try checkListElement(close: close)
            throw Failure(Self.missingSeparator(before: close), current.range)
        }
        guard current.kind == .punctuation(close) else {
            try checkListElement(close: close)
            return nil
        }
        let range = container.start..<current.range.upperBound
        try advance()
        depth -= 1
        if case .call(let name) = container.kind {
            return try Self.construct(name, container.arguments, range: range, options: options)
        }
        return Parsed(value: .array(BSONDocument(array: container.values)), range: range)
    }

    /// What a list lacks after an element, built only when it does.
    private static func missingSeparator(before close: UInt16) -> String {
        close == 0x5D
            ? String(localized: "shellParser.expectedCommaOrBracket", defaultValue: "Expected ',' or ']' after a value")
            : String(
                localized: "shellParser.expectedCommaOrParenthesis",
                defaultValue: "Expected ',' or ')' after an argument")
    }

    /// Rejects elisions (`[1,,2]`) and a missing close bracket before an element.
    private func checkListElement(close: UInt16) throws(Failure) {
        if current.kind == .punctuation(0x2C) {
            throw Failure(
                String(localized: "shellParser.unexpectedComma", defaultValue: "Unexpected ','"), current.range)
        }
        if current.kind == .end {
            throw Failure(
                String(
                    localized: "shellParser.expectedCharacter",
                    defaultValue: "Expected '\(String(decoding: [close], as: UTF16.self))'"), current.range)
        }
    }

    /// Consumes a scalar, or the opening of a container (and, for objects, its first key).
    private mutating func startValue() throws(Failure) -> Start {
        let token = current
        switch token.kind {
        case .punctuation(0x7B):
            try enter(token.range)
            try advance()
            if current.kind == .punctuation(0x7D) {
                return .value(try closeObject(start: token.range.lowerBound, []))
            }
            let key = try parseKey()
            return .opened(Container(kind: .object, start: token.range.lowerBound, key: key))
        case .punctuation(0x5B):
            try enter(token.range)
            try advance()
            if current.kind == .punctuation(0x5D) {
                let range = token.range.lowerBound..<current.range.upperBound
                try advance()
                depth -= 1
                return .value(Parsed(value: .array(BSONDocument()), range: range))
            }
            try checkListElement(close: 0x5D)
            return .opened(Container(kind: .array, start: token.range.lowerBound))
        case .punctuation(0x2D), .punctuation(0x2B):
            return .value(try parseSigned())
        case .string:
            try advance()
            return .value(Parsed(value: .string(token.text), range: token.range))
        case .number:
            try advance()
            return .value(try number(token.number ?? NumberLiteral(body: .nan), range: token.range))
        case .regex:
            try advance()
            return .value(Parsed(value: try regexLiteral(token), range: token.range))
        case .word:
            return try startWord()
        case .end:
            throw Failure(
                String(localized: "shellParser.expectedAValue", defaultValue: "Expected a value"), token.range)
        default:
            throw Failure(
                String(
                    localized: "shellParser.expectedAValueButFound",
                    defaultValue: "Expected a value but found \(describe(token))"), token.range)
        }
    }

    private mutating func parseSigned() throws(Failure) -> Parsed {
        let sign = current
        try advance()
        var literal: NumberLiteral
        switch current.kind {
        case .number: literal = current.number ?? NumberLiteral(body: .nan)
        case .word where current.text == "Infinity": literal = NumberLiteral(body: .infinity)
        case .word where current.text == "NaN": literal = NumberLiteral(body: .nan)
        default:
            let symbol = sign.kind == .punctuation(0x2D) ? "-" : "+"
            throw Failure(
                String(
                    localized: "shellParser.expectedNumberAfterSign",
                    defaultValue: "Expected a number after '\(symbol)'"),
                current.range)
        }
        literal.negative = sign.kind == .punctuation(0x2D)
        let range = sign.range.lowerBound..<current.range.upperBound
        try advance()
        return try number(literal, range: range)
    }

    private mutating func closeObject(start: Int, _ elements: [(String, BSONValue)]) throws(Failure) -> Parsed {
        let range = start..<current.range.upperBound
        try advance()
        depth -= 1
        do throws(ShellConversionError) {
            if let converted = try ShellConstructors.extendedJSON(elements) {
                return Parsed(value: converted, range: range)
            }
        } catch {
            throw Failure(error.message, range)
        }
        // Keys were checked for NUL, so building can't fail.
        let document = (try? BSONDocument(elements)) ?? BSONDocument()
        return Parsed(value: .document(document), range: range)
    }

    /// A key and its `:`.
    private mutating func parseKey() throws(Failure) -> String {
        let token = current
        let key: String
        switch token.kind {
        case .word, .string:
            key = token.text
        case .number:
            guard case .integer(let digits)? = token.number?.body else {
                throw Failure(
                    String(
                        localized: "shellParser.numericKeysMustBeIntegers",
                        defaultValue: "Numeric keys must be plain integers; put the key in quotes"), token.range)
            }
            key = digits
        case .punctuation(0x2C):
            throw Failure(String(localized: "shellParser.unexpectedComma", defaultValue: "Unexpected ','"), token.range)
        case .end:
            throw Failure(
                String(localized: "shellParser.expectedClosingBrace", defaultValue: "Expected '}'"), token.range)
        default:
            throw Failure(
                String(localized: "shellParser.expectedAKeyOr", defaultValue: "Expected a key or '}'"), token.range)
        }
        guard !key.utf8.contains(0) else {
            throw Failure(
                String(localized: "shellParser.keyContainsNul", defaultValue: "Keys can't contain the NUL character"),
                token.range)
        }
        try advance()
        try expect(0x3A, String(localized: "shellParser.expectedAfterKey", defaultValue: "Expected ':' after key"))
        return key
    }

    private mutating func startWord() throws(Failure) -> Start {
        let token = current
        switch token.text {
        case "true", "false":
            try advance()
            return .value(Parsed(value: .bool(token.text == "true"), range: token.range))
        case "null":
            try advance()
            return .value(Parsed(value: .null, range: token.range))
        case "undefined":
            try advance()
            return .value(Parsed(value: .undefined, range: token.range))
        case "Infinity", "NaN":
            try advance()
            let literal = NumberLiteral(body: token.text == "NaN" ? .nan : .infinity)
            return .value(try number(literal, range: token.range))
        case "new":
            try advance()
            guard current.kind == .word, ShellConstructors.names.contains(current.text) else {
                let what =
                    current.kind == .word
                    ? String(
                        localized: "shellParser.unknownConstructor", defaultValue: "Unknown constructor \(current.text)"
                    ) : String(localized: "shellParser.expectedAConstructor", defaultValue: "Expected a constructor")
                throw Failure(what, current.range)
            }
            return try startCall(start: token.range.lowerBound)
        case "MinKey", "MaxKey":
            if peek().kind == .punctuation(0x28) { return try startCall(start: token.range.lowerBound) }
            try advance()
            return .value(Parsed(value: token.text == "MinKey" ? .minKey : .maxKey, range: token.range))
        default:
            if ShellConstructors.names.contains(token.text) { return try startCall(start: token.range.lowerBound) }
            if peek().kind == .punctuation(0x28) {
                throw Failure(
                    String(localized: "shellParser.unknownFunction", defaultValue: "Unknown function \(token.text)"),
                    token.range)
            }
            throw Failure(
                String(
                    localized: "shellParser.unexpectedIdentifier",
                    defaultValue: "Unexpected identifier '\(token.text)'; put strings in quotes"), token.range)
        }
    }

    /// `Name(` with `current` on the name; `start` includes a leading `new`.
    private mutating func startCall(start: Int) throws(Failure) -> Start {
        let name = current.text
        try advance()
        guard current.kind == .punctuation(0x28) else {
            throw Failure(
                String(localized: "shellParser.expectedParenthesisAfter", defaultValue: "Expected '(' after \(name)"),
                current.range)
        }
        try enter(current.range)
        try advance()
        if current.kind == .punctuation(0x29) {
            let end = current.range.upperBound
            try advance()
            depth -= 1
            return .value(try Self.construct(name, [], range: start..<end, options: options))
        }
        try checkListElement(close: 0x29)
        return .opened(Container(kind: .call(name: name), start: start))
    }

    private static func construct(
        _ name: String, _ arguments: [Parsed], range: Range<Int>, options: ShellParser.Options
    ) throws(Failure) -> Parsed {
        let constructors = ShellConstructors(options: options)
        do throws(ShellConversionError) {
            let value = try constructors.call(name, arguments.map { ($0.value, $0.decimalText) })
            return Parsed(value: value, range: range)
        } catch {
            throw Failure(error.message, error.argument.map { arguments[$0].range } ?? range)
        }
    }

    // MARK: Literals

    private func number(_ literal: NumberLiteral, range: Range<Int>) throws(Failure) -> Parsed {
        let sign = literal.negative ? "-" : ""
        switch literal.body {
        case .integer(let digits):
            let text = sign + digits
            if let value = Int64(text) {
                if value == 0, literal.negative { return Parsed(value: .double(-0.0), range: range, decimalText: text) }
                let bson = Int32(exactly: value).map(BSONValue.int32) ?? .int64(value)
                return Parsed(value: bson, range: range, decimalText: text)
            }
            return Parsed(value: .double(Double(text) ?? .nan), range: range, decimalText: text)
        case .float(let text):
            return Parsed(value: .double(Double(sign + text) ?? .nan), range: range, decimalText: sign + text)
        case .radix(let magnitude):
            guard let magnitude else {
                throw Failure(
                    String(localized: "shellParser.numberIsTooLarge", defaultValue: "Number is too large"), range)
            }
            let text = sign + String(magnitude)
            if let value = Int64(text) {
                if value == 0, literal.negative { return Parsed(value: .double(-0.0), range: range, decimalText: text) }
                let bson = Int32(exactly: value).map(BSONValue.int32) ?? .int64(value)
                return Parsed(value: bson, range: range, decimalText: text)
            }
            let double = Double(magnitude)
            return Parsed(value: .double(literal.negative ? -double : double), range: range, decimalText: text)
        case .bigint(let decimal, let radix):
            let text = sign + (decimal ?? radix.map { String($0) } ?? "")
            guard let value = Int64(text) else {
                throw Failure(
                    String(
                        localized: "shellParser.bigIntOutOfRange", defaultValue: "BigInt is outside the int64 range"),
                    range)
            }
            return Parsed(value: .int64(value), range: range, decimalText: text)
        case .infinity:
            return Parsed(
                value: .double(literal.negative ? -.infinity : .infinity), range: range,
                decimalText: sign + "Infinity")
        case .nan:
            return Parsed(value: .double(.nan), range: range, decimalText: "NaN")
        }
    }

    private func regexLiteral(_ token: RawToken) throws(Failure) -> BSONValue {
        let options: String
        do throws(ShellConversionError) {
            options = try ShellConstructors.regexOptions(token.flags)
        } catch {
            throw Failure(error.message, token.range)
        }
        guard !token.text.utf8.contains(0) else {
            throw Failure(
                String(
                    localized: "shellParser.regexContainsNul",
                    defaultValue: "Regular expressions can't contain the NUL character"), token.range)
        }
        return .regex(BSONRegex(pattern: token.text, options: options))
    }
}
