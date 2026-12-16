/// One raw token of mongosh/Compass query text. Shared by `ShellParser` (which consumes it) and
/// `ShellLexer` (which classifies it for highlighting). Offsets are UTF-16 code units, like `NSString`.
struct RawToken: Sendable {
    enum Kind: Sendable, Equatable {
        case punctuation(UInt16)
        /// An identifier, possibly dotted (`a.b.0`): a key, keyword or constructor name.
        case word
        case string
        case number
        case regex
        case comment
        case invalid
        case end
    }

    var kind: Kind
    var range: Range<Int>
    /// Word: the identifier. String: the decoded value. Regex: the pattern source.
    var text = ""
    /// Regex flags.
    var flags = ""
    var number: NumberLiteral?
    /// Set when the token is malformed; `errorRange` narrows it (e.g. to one bad escape).
    var error: String?
    var errorRange: Range<Int>?
}

/// A numeric literal kept as written, so constructors like `NumberDecimal(1.10)` stay exact.
struct NumberLiteral: Sendable, Equatable {
    enum Body: Sendable, Equatable {
        /// Decimal digits with no fraction or exponent.
        case integer(String)
        /// `0x…`, `0o…`, `0b…` magnitude (nil when it overflows 128 bits).
        case radix(UInt128?)
        /// Has a fraction or exponent: always a double.
        case float(String)
        /// `123n` / `0x1Fn`: a JS BigInt, which mongosh stores as int64.
        case bigint(decimal: String?, radix: UInt128?)
        case infinity
        case nan
    }

    var negative = false
    var body: Body
}

/// A hand-written scanner over UTF-16 code units. Never throws: malformed input becomes `.invalid`
/// tokens (or tokens with `error` set), so the lexer stays tolerant and the parser reports positions.
struct ShellScanner {
    let units: [UInt16]
    var position = 0

    init(_ text: String) {
        units = Array(text.utf16)
    }

    // MARK: Character classes

    static func isLineTerminator(_ u: UInt16) -> Bool {
        u == 0x0A || u == 0x0D || u == 0x2028 || u == 0x2029
    }

    static func isWhitespace(_ u: UInt16) -> Bool {
        switch u {
        case 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x20, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F,
            0x3000, 0xFEFF:
            true
        default: false
        }
    }

    static func isDigit(_ u: UInt16) -> Bool { u >= 0x30 && u <= 0x39 }

    static func hexValue(_ u: UInt16) -> UInt8? {
        switch u {
        case 0x30...0x39: UInt8(u - 0x30)
        case 0x41...0x46: UInt8(u - 0x41 + 10)
        case 0x61...0x66: UInt8(u - 0x61 + 10)
        default: nil
        }
    }

    /// The scalar starting at `index` and its width in code units (1 or 2).
    func scalar(at index: Int) -> (Unicode.Scalar, Int)? {
        guard index < units.count else { return nil }
        let u = units[index]
        if UTF16.isLeadSurrogate(u), index + 1 < units.count, UTF16.isTrailSurrogate(units[index + 1]) {
            let value = 0x10000 + ((UInt32(u) - 0xD800) << 10) + (UInt32(units[index + 1]) - 0xDC00)
            return Unicode.Scalar(value).map { ($0, 2) }
        }
        return Unicode.Scalar(UInt32(u)).map { ($0, 1) } ?? ("\u{FFFD}", 1)
    }

    func identifierStartWidth(at index: Int) -> Int? {
        guard let (scalar, width) = scalar(at: index) else { return nil }
        if scalar.isASCII {
            let v = scalar.value
            let ok = (v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A) || v == 0x5F || v == 0x24
            return ok ? width : nil
        }
        return scalar.properties.isIDStart ? width : nil
    }

    func identifierPartWidth(at index: Int) -> Int? {
        if let width = identifierStartWidth(at: index) { return width }
        guard let (scalar, width) = scalar(at: index) else { return nil }
        if scalar.isASCII { return Self.isDigit(units[index]) ? width : nil }
        let zeroWidthJoiners = scalar.value == 0x200C || scalar.value == 0x200D
        return scalar.properties.isIDContinue || zeroWidthJoiners ? width : nil
    }

    func string(_ range: Range<Int>) -> String {
        Self.string(units[range])
    }

    /// The text of UTF-16 units; plain ASCII (most keys, words and values) without transcoding, which parsing large
    /// payloads spent much of its time in (QA F-M11-5).
    static func string(_ units: ArraySlice<UInt16>) -> String {
        guard units.allSatisfy({ $0 < 0x80 }) else { return String(decoding: units, as: UTF16.self) }
        return String(unsafeUninitializedCapacity: units.count) { buffer in
            for (offset, unit) in units.enumerated() { buffer[offset] = UInt8(truncatingIfNeeded: unit) }
            return units.count
        }
    }

    // MARK: Tokens

    /// The next token after whitespace (comments are returned as tokens). `.end` at the end of input.
    mutating func next() -> RawToken {
        while position < units.count, Self.isWhitespace(units[position]) { position += 1 }
        let start = position
        guard position < units.count else { return RawToken(kind: .end, range: start..<start) }
        let u = units[position]
        switch u {
        case 0x7B, 0x7D, 0x5B, 0x5D, 0x28, 0x29, 0x3A, 0x2C, 0x2D, 0x2B:  // { } [ ] ( ) : , - +
            position += 1
            return RawToken(kind: .punctuation(u), range: start..<position)
        case 0x22, 0x27:  // " '
            return scanString(quote: u)
        case 0x2F:  // /
            let following = position + 1 < units.count ? units[position + 1] : 0
            if following == 0x2F { return scanLineComment() }
            if following == 0x2A { return scanBlockComment() }
            return scanRegex()
        case 0x30...0x39:
            return scanNumber()
        case 0x2E where position + 1 < units.count && Self.isDigit(units[position + 1]):
            return scanNumber()
        default:
            if identifierStartWidth(at: position) != nil { return scanWord() }
            let width = scalar(at: position)?.1 ?? 1
            position += width
            let character = string(start..<position)
            return RawToken(
                kind: .invalid, range: start..<position,
                error: String(
                    localized: "shellScanner.unexpectedCharacter", defaultValue: "Unexpected character '\(character)'"))
        }
    }

    private mutating func scanWord() -> RawToken {
        let start = position
        while let width = identifierPartWidth(at: position) { position += width }
        // Dotted paths (`a.b.0`) are one word: Compass rejects them unquoted, but they're unambiguous in
        // key position and it's what people type.
        while position + 1 < units.count, units[position] == 0x2E,
            identifierPartWidth(at: position + 1) != nil
        {
            position += 1
            while let width = identifierPartWidth(at: position) { position += width }
        }
        return RawToken(kind: .word, range: start..<position, text: string(start..<position))
    }

    private mutating func scanLineComment() -> RawToken {
        let start = position
        while position < units.count, !Self.isLineTerminator(units[position]) { position += 1 }
        return RawToken(kind: .comment, range: start..<position)
    }

    private mutating func scanBlockComment() -> RawToken {
        let start = position
        position += 2
        while position + 1 < units.count {
            if units[position] == 0x2A, units[position + 1] == 0x2F {
                position += 2
                return RawToken(kind: .comment, range: start..<position)
            }
            position += 1
        }
        position = units.count
        return RawToken(
            kind: .invalid, range: start..<position,
            error: String(localized: "shellScanner.unterminatedComment", defaultValue: "Unterminated comment"))
    }

    private mutating func scanRegex() -> RawToken {
        let start = position
        position += 1
        var inClass = false
        while position < units.count {
            let u = units[position]
            if Self.isLineTerminator(u) { break }
            if u == 0x5C {  // backslash escapes the next character
                position += 1
                if position < units.count, Self.isLineTerminator(units[position]) { break }
                position += 1
                continue
            }
            if u == 0x5B {
                inClass = true
            } else if u == 0x5D {
                inClass = false
            } else if u == 0x2F, !inClass {
                let pattern = string(start + 1..<position)
                position += 1
                let flagsStart = position
                while let width = identifierPartWidth(at: position) { position += width }
                return RawToken(
                    kind: .regex, range: start..<position, text: pattern, flags: string(flagsStart..<position))
            }
            position += 1
        }
        position = min(position, units.count)
        return RawToken(
            kind: .invalid, range: start..<position,
            error: String(
                localized: "shellScanner.unterminatedRegularExpression", defaultValue: "Unterminated regular expression"
            ))
    }

    // MARK: Strings

    private mutating func scanString(quote: UInt16) -> RawToken {
        let start = position
        // Most strings have no escapes: their text comes straight from the units.
        var end = start + 1
        while end < units.count {
            let unit = units[end]
            if unit == quote || unit == 0x5C || unit == 0x0A || unit == 0x0D { break }
            end += 1
        }
        if end < units.count, units[end] == quote {
            position = end + 1
            var token = RawToken(kind: .string, range: start..<position)
            token.text = Self.string(units[start + 1..<end])
            return token
        }
        position += 1
        var decoded: [UInt16] = []
        var error: String?
        var errorRange: Range<Int>?
        func fail(_ message: String, _ range: Range<Int>) {
            if error == nil {
                error = message
                errorRange = range
            }
        }
        while position < units.count {
            let u = units[position]
            if u == quote {
                position += 1
                var token = RawToken(kind: .string, range: start..<position)
                token.text = String(decoding: decoded, as: UTF16.self)
                token.error = error
                token.errorRange = errorRange
                return token
            }
            if u == 0x0A || u == 0x0D { break }
            if u == 0x5C {
                let escapeStart = position
                switch scanEscape() {
                case .units(let value): decoded += value
                case .failure(let message): fail(message, escapeStart..<max(position, escapeStart + 1))
                }
                continue
            }
            decoded.append(u)
            position += 1
        }
        let range = start..<position
        return RawToken(
            kind: .invalid, range: range,
            error: String(localized: "shellScanner.unterminatedString", defaultValue: "Unterminated string"),
            errorRange: range)
    }

    private enum Escape {
        case units([UInt16])
        case failure(String)
    }

    /// Decodes one escape sequence starting at the backslash. Lone surrogates are rejected because they
    /// can't be encoded as UTF-8 (BSON strings are UTF-8).
    private mutating func scanEscape() -> Escape {
        position += 1
        guard position < units.count else {
            return .failure(String(localized: "shellScanner.unterminatedString", defaultValue: "Unterminated string"))
        }
        let u = units[position]
        position += 1
        switch u {
        case 0x6E: return .units([0x0A])  // n
        case 0x74: return .units([0x09])  // t
        case 0x72: return .units([0x0D])  // r
        case 0x62: return .units([0x08])  // b
        case 0x66: return .units([0x0C])  // f
        case 0x76: return .units([0x0B])  // v
        case 0x0A, 0x2028, 0x2029: return .units([])  // line continuation
        case 0x0D:
            if position < units.count, units[position] == 0x0A { position += 1 }
            return .units([])
        case 0x30 where position >= units.count || !Self.isDigit(units[position]):
            return .units([0])
        case 0x30...0x39:
            return .failure(
                String(
                    localized: "shellScanner.octalEscapeSequencesArentAllowed",
                    defaultValue: "Octal escape sequences aren't allowed"))
        case 0x78:  // x
            guard let value = readHex(count: 2) else {
                return .failure(
                    String(
                        localized: "shellScanner.invalidHexEscape",
                        defaultValue: "Invalid \\x escape: expected 2 hex digits"))
            }
            return .units([UInt16(value)])
        case 0x75:  // u
            guard let first = readUnicodeEscape() else {
                return .failure(
                    String(localized: "shellScanner.invalidUnicodeEscape", defaultValue: "Invalid \\u escape"))
            }
            if first > 0xFFFF {
                guard let scalar = Unicode.Scalar(first) else {
                    return .failure(
                        String(localized: "shellScanner.invalidUnicodeEscape", defaultValue: "Invalid \\u escape"))
                }
                return .units(Array(String(scalar).utf16))
            }
            if UTF16.isTrailSurrogate(UInt16(first)) {
                return .failure(
                    String(
                        localized: "shellScanner.loneSurrogateInUEscape", defaultValue: "Lone surrogate in \\u escape"))
            }
            guard UTF16.isLeadSurrogate(UInt16(first)) else { return .units([UInt16(first)]) }
            let save = position
            if position + 1 < units.count, units[position] == 0x5C, units[position + 1] == 0x75 {
                position += 2
                if let second = readUnicodeEscape(), second <= 0xFFFF, UTF16.isTrailSurrogate(UInt16(second)) {
                    return .units([UInt16(first), UInt16(second)])
                }
            }
            position = save
            return .failure(
                String(localized: "shellScanner.loneSurrogateInUEscape", defaultValue: "Lone surrogate in \\u escape"))
        default:
            // JS identity escapes: `\"`, `\'`, `\\`, `\/` and any other character stand for themselves.
            var value = [u]
            if UTF16.isLeadSurrogate(u), position < units.count, UTF16.isTrailSurrogate(units[position]) {
                value.append(units[position])
                position += 1
            }
            return .units(value)
        }
    }

    private mutating func readHex(count: Int) -> UInt32? {
        guard position + count <= units.count else { return nil }
        var value: UInt32 = 0
        for offset in 0..<count {
            guard let digit = Self.hexValue(units[position + offset]) else { return nil }
            value = value << 4 | UInt32(digit)
        }
        position += count
        return value
    }

    /// `XXXX` or `{X…}` after `\u`.
    private mutating func readUnicodeEscape() -> UInt32? {
        guard position < units.count, units[position] == 0x7B else { return readHex(count: 4) }
        var cursor = position + 1
        var value: UInt32 = 0
        var digits = 0
        while cursor < units.count, let digit = Self.hexValue(units[cursor]) {
            value = value << 4 | UInt32(digit)
            digits += 1
            guard value <= 0x10FFFF else { return nil }
            cursor += 1
        }
        guard digits > 0, cursor < units.count, units[cursor] == 0x7D else { return nil }
        position = cursor + 1
        return value
    }

    // MARK: Numbers

    private mutating func scanNumber() -> RawToken {
        let start = position
        var body: NumberLiteral.Body
        var error: String?
        let radixBase: UInt128? =
            if units[position] == 0x30, position + 1 < units.count {
                switch units[position + 1] | 0x20 {
                case 0x78: 16
                case 0x6F: 8
                case 0x62: 2
                default: nil
                }
            } else { nil }
        if let base = radixBase {
            position += 2
            var magnitude: UInt128? = 0
            let digitsStart = position
            while position < units.count, let digit = Self.hexValue(units[position]), UInt128(digit) < base {
                let (product, overflow1) = (magnitude ?? 0).multipliedReportingOverflow(by: base)
                let (sum, overflow2) = product.addingReportingOverflow(UInt128(digit))
                magnitude = magnitude == nil || overflow1 || overflow2 ? nil : sum
                position += 1
            }
            if position == digitsStart {
                error = String(
                    localized: "shellScanner.digitsAfterPrefix",
                    defaultValue: "Invalid number: expected digits after the prefix")
            }
            body = .radix(magnitude)
            if position < units.count, units[position] == 0x6E {
                position += 1
                body = .bigint(decimal: nil, radix: magnitude)
            }
        } else {
            let integerStart = position
            while position < units.count, Self.isDigit(units[position]) { position += 1 }
            let integerDigits = position - integerStart
            var isFloat = false
            if position < units.count, units[position] == 0x2E {
                isFloat = true
                position += 1
                while position < units.count, Self.isDigit(units[position]) { position += 1 }
            }
            if position < units.count, units[position] | 0x20 == 0x65 {
                isFloat = true
                position += 1
                if position < units.count, units[position] == 0x2B || units[position] == 0x2D { position += 1 }
                let exponentStart = position
                while position < units.count, Self.isDigit(units[position]) { position += 1 }
                if position == exponentStart {
                    error = String(
                        localized: "shellScanner.digitsInExponent",
                        defaultValue: "Invalid number: expected digits in the exponent")
                }
            }
            if integerDigits > 1, units[integerStart] == 0x30 {
                error = String(
                    localized: "shellScanner.numbersCantHaveLeadingZeros",
                    defaultValue: "Numbers can't have leading zeros")
            }
            let text = string(start..<position)
            body = isFloat ? .float(text) : .integer(text)
            if !isFloat, position < units.count, units[position] == 0x6E {
                position += 1
                body = .bigint(decimal: text, radix: nil)
            }
        }
        if identifierPartWidth(at: position) != nil {
            while let width = identifierPartWidth(at: position) { position += width }
            error = String(localized: "shellScanner.invalidNumber", defaultValue: "Invalid number")
        }
        var token = RawToken(kind: .number, range: start..<position, number: NumberLiteral(body: body))
        if let error {
            token.kind = .invalid
            token.error = error
        }
        return token
    }
}
