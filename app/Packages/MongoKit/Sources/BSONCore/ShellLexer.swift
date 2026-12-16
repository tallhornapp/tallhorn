/// A classified span of query text for syntax highlighting and bracket matching.
public struct ShellToken: Sendable, Hashable {
    public enum Kind: Sendable, Hashable {
        /// `{ } [ ] ( ) : ,` and a sign that isn't part of a number.
        case punctuation
        /// An object key (quoted or not) that doesn't start with `$`.
        case key
        /// A `$`-prefixed key such as `$gt` or `$and`.
        case operatorKey
        case string
        /// Including a directly attached sign (`-5`).
        case number
        /// `true`, `false`, `null`, `undefined`, `Infinity`, `NaN`, `new`.
        case keyword
        /// A known constructor name (`ObjectId`, `ISODate`, `MinKey`, …).
        case function
        /// A bare word the parser won't accept: an unknown function or an unquoted string.
        case identifier
        case regex
        case comment
        /// Malformed text: an unterminated string/comment/regex, a bad escape or number, a stray character.
        case invalid
    }

    public let kind: Kind
    /// UTF-16 range in the source text.
    public let range: Range<Int>
    /// Why an `.invalid` token is malformed.
    public let message: String?

    public init(kind: Kind, range: Range<Int>, message: String? = nil) {
        self.kind = kind
        self.range = range
        self.message = message
    }
}

/// Tolerant tokenizer for highlighting: never throws, covers every non-whitespace character, and marks
/// malformed regions `.invalid` instead of stopping.
public enum ShellLexer {
    static let keywords: Set<String> = ["true", "false", "null", "undefined", "Infinity", "NaN", "new"]

    public static func tokens(in text: String) -> [ShellToken] {
        var scanner = ShellScanner(text)
        var raw: [RawToken] = []
        while true {
            let token = scanner.next()
            if token.kind == .end { break }
            raw.append(token)
        }
        return classify(raw)
    }

    static func classify(_ raw: [RawToken]) -> [ShellToken] {
        var result: [ShellToken] = []
        result.reserveCapacity(raw.count)
        var index = 0
        func nextSignificant(after i: Int) -> RawToken? {
            var j = i + 1
            while j < raw.count, raw[j].kind == .comment { j += 1 }
            return j < raw.count ? raw[j] : nil
        }
        while index < raw.count {
            let token = raw[index]
            let isKey = nextSignificant(after: index)?.kind == .punctuation(0x3A)
            let kind: ShellToken.Kind
            var range = token.range
            if token.error != nil {
                kind = .invalid
            } else {
                switch token.kind {
                case .punctuation(let u):
                    // A sign glued to the number after it highlights as part of that number.
                    if u == 0x2D || u == 0x2B, index + 1 < raw.count, raw[index + 1].kind == .number,
                        raw[index + 1].error == nil, raw[index + 1].range.lowerBound == token.range.upperBound
                    {
                        index += 1
                        range = token.range.lowerBound..<raw[index].range.upperBound
                        kind = .number
                    } else {
                        kind = .punctuation
                    }
                case .word:
                    if isKey {
                        kind = token.text.hasPrefix("$") ? .operatorKey : .key
                    } else if keywords.contains(token.text) {
                        kind = .keyword
                    } else if ShellConstructors.names.contains(token.text) {
                        kind = .function
                    } else {
                        kind = .identifier
                    }
                case .string:
                    kind = isKey ? (token.text.hasPrefix("$") ? .operatorKey : .key) : .string
                case .number:
                    kind = isKey ? .key : .number
                case .regex:
                    kind = .regex
                default:  // .comment (scanner never returns .end or error-free .invalid here)
                    kind = .comment
                }
            }
            result.append(ShellToken(kind: kind, range: range, message: token.error))
            index += 1
        }
        return result
    }
}
