/// Lays JSON text out on several lines, the way mongosh prints documents: the outermost object or array has one member
/// per line, and a nested object or array stays on one line when it fits in `width` columns
/// (`{ "$oid": "…" }`, `[1, 2]`). Only the whitespace between tokens changes: strings, numbers and literals are copied
/// byte for byte, so the text parses to exactly the same document. Text that isn't one JSON object or array
/// (unbalanced brackets, a key that isn't a string, something after the end) comes back unchanged.
struct JSONLayout {
    private struct Malformed: Error {}

    private enum Kind { case open, close, colon, comma, atom }

    private struct Token {
        var kind: Kind
        var range: Range<Int>
    }

    static let indent = 2

    private let text: [UInt8]
    private let tokens: [Token]
    /// For each opening token, the index of its closing token and the length of the container on one line.
    private var closes: [Int]
    private var lengths: [Int]
    private let width: Int
    private var output: [UInt8] = []
    private var column = 0

    static func indented(_ text: [UInt8], width: Int = 80) -> [UInt8] {
        guard let tokens = tokens(in: text) else { return text }
        var layout = JSONLayout(text: text, tokens: tokens, width: width)
        do throws(Malformed) {
            try layout.measure()
            guard layout.closes.first == tokens.count - 1 else { return text }
            _ = try layout.value(at: 0, depth: 0, isRoot: true, trailing: 0)
        } catch {
            return text
        }
        return layout.output
    }

    private init(text: [UInt8], tokens: [Token], width: Int) {
        self.text = text
        self.tokens = tokens
        self.width = width
        closes = Array(repeating: -1, count: tokens.count)
        lengths = Array(repeating: 0, count: tokens.count)
        output.reserveCapacity(text.count + text.count / 4)
    }

    /// Punctuation, strings (escapes included) and everything else up to the next delimiter (numbers, literals).
    private static func tokens(in text: [UInt8]) -> [Token]? {
        var tokens: [Token] = []
        var index = 0
        while index < text.count {
            let byte = text[index]
            let kind: Kind
            var end = index + 1
            switch byte {
            case 0x20, 0x09, 0x0A, 0x0D:
                index += 1
                continue
            case UInt8(ascii: "{"), UInt8(ascii: "["): kind = .open
            case UInt8(ascii: "}"), UInt8(ascii: "]"): kind = .close
            case UInt8(ascii: ":"): kind = .colon
            case UInt8(ascii: ","): kind = .comma
            case UInt8(ascii: "\""):
                kind = .atom
                while end < text.count, text[end] != UInt8(ascii: "\"") {
                    end += text[end] == UInt8(ascii: "\\") ? 2 : 1
                }
                guard end < text.count else { return nil }
                end += 1
            default:
                kind = .atom
                while end < text.count, !isDelimiter(text[end]) { end += 1 }
            }
            tokens.append(Token(kind: kind, range: index..<end))
            index = end
        }
        return tokens.first?.kind == .open ? tokens : nil
    }

    static func isWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }

    private static func isDelimiter(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x20, 0x09, 0x0A, 0x0D, UInt8(ascii: "{"), UInt8(ascii: "}"), UInt8(ascii: "["), UInt8(ascii: "]"),
            UInt8(ascii: ":"), UInt8(ascii: ","), UInt8(ascii: "\""):
            true
        default: false
        }
    }

    private func isObject(_ index: Int) -> Bool { text[tokens[index].range.lowerBound] == UInt8(ascii: "{") }

    /// Matches brackets, checks that separators sit between values (`[1 2]` isn't JSON, and laying it out would
    /// join its values), and measures every container as `compact` writes it.
    private mutating func measure() throws(Malformed) {
        var open: [(index: Int, length: Int)] = []
        for (index, token) in tokens.enumerated() {
            try checkSeparator(before: index, insideObject: open.last.map { isObject($0.index) })
            switch token.kind {
            case .open:
                open.append((index, 0))
            case .close:
                guard let container = open.popLast() else { throw Malformed() }
                let closesObject = text[token.range.lowerBound] == UInt8(ascii: "}")
                guard closesObject == isObject(container.index) else { throw Malformed() }
                let isEmpty = index == container.index + 1
                let length = isEmpty ? 2 : container.length + (closesObject ? 4 : 2)
                closes[container.index] = index
                lengths[container.index] = length
                if !open.isEmpty { open[open.count - 1].length += length }
            case .colon, .comma:
                guard !open.isEmpty else { throw Malformed() }
                open[open.count - 1].length += 2
            case .atom:
                guard !open.isEmpty else { throw Malformed() }
                open[open.count - 1].length += token.range.count
            }
        }
        guard open.isEmpty else { throw Malformed() }
    }

    /// A value (an atom or an opening bracket) must follow an opening bracket, a comma or (in an object) a colon; a
    /// comma or colon must follow a value; a key-colon pair alternates in objects.
    private func checkSeparator(before index: Int, insideObject: Bool?) throws(Malformed) {
        guard index > 0, let insideObject else { return }
        let previous = tokens[index - 1].kind
        let afterValue = previous == .atom || previous == .close
        switch tokens[index].kind {
        case .atom, .open:
            guard !afterValue else { throw Malformed() }
            if previous == .colon, !insideObject { throw Malformed() }
        case .comma, .colon:
            guard afterValue else { throw Malformed() }
            if tokens[index].kind == .colon, !insideObject { throw Malformed() }
        case .close:
            guard previous != .comma, previous != .colon else { throw Malformed() }
        }
    }

    /// Writes the value that starts at token `index`; returns the index after it. `trailing` is what follows it on
    /// its line (a comma).
    private mutating func value(at index: Int, depth: Int, isRoot: Bool, trailing: Int) throws(Malformed) -> Int {
        guard index < tokens.count else { throw Malformed() }
        let token = tokens[index]
        switch token.kind {
        case .atom:
            write(text[token.range])
            return index + 1
        case .open:
            break
        case .close, .colon, .comma:
            throw Malformed()
        }
        let close = closes[index]
        if close == index + 1 || (!isRoot && column + lengths[index] + trailing <= width) {
            compact(index...close)
            return close + 1
        }
        let keyed = isObject(index)
        write(text[token.range])
        var next = index + 1
        while next < close {
            newline(depth: depth + 1)
            if keyed {
                guard next + 1 < close, tokens[next].kind == .atom,
                    text[tokens[next].range.lowerBound] == UInt8(ascii: "\""),
                    tokens[next + 1].kind == .colon
                else { throw Malformed() }
                write(text[tokens[next].range])
                write(Self.colon)
                next += 2
            }
            guard next < close else { throw Malformed() }
            let end = tokens[next].kind == .open ? closes[next] + 1 : next + 1
            guard end <= close else { throw Malformed() }
            let hasComma = tokens[end].kind == .comma
            next = try value(at: next, depth: depth + 1, isRoot: false, trailing: hasComma ? 1 : 0)
            if hasComma {
                guard end + 1 < close else { throw Malformed() }  // a comma before the closing bracket
                write(text[tokens[end].range])
                next = end + 1
            } else if next != close {
                throw Malformed()
            }
        }
        newline(depth: depth)
        write(text[tokens[close].range])
        return close + 1
    }

    private static let space = Array(" ".utf8)
    private static let colon = Array(": ".utf8)
    private static let comma = Array(", ".utf8)

    /// `{ "a": 1, "b": [1, 2] }`, `{}`, `[]`.
    private mutating func compact(_ range: ClosedRange<Int>) {
        for index in range {
            let token = tokens[index]
            switch token.kind {
            case .open:
                write(text[token.range])
                if isObject(index), tokens[index + 1].kind != .close { write(Self.space) }
            case .close:
                if text[token.range.lowerBound] == UInt8(ascii: "}"), tokens[index - 1].kind != .open {
                    write(Self.space)
                }
                write(text[token.range])
            case .colon: write(Self.colon)
            case .comma: write(Self.comma)
            case .atom: write(text[token.range])
            }
        }
    }

    private mutating func write(_ bytes: some Collection<UInt8>) {
        output.append(contentsOf: bytes)
        column += bytes.count
    }

    private mutating func newline(depth: Int) {
        output.append(UInt8(ascii: "\n"))
        output.append(contentsOf: repeatElement(UInt8(ascii: " "), count: depth * Self.indent))
        column = depth * Self.indent
    }
}
