/// Where the cursor is in query text, for autocomplete: typing a key or a value, inside which objects,
/// and the word typed so far. Works on incomplete and malformed text.
public struct ShellCompletionContext: Sendable, Hashable {
    public enum Position: Sendable, Hashable {
        /// Typing an object key (field name or operator).
        case key
        /// Typing a value (in an object, array, constructor call or at the top level).
        case value
        /// Nothing to complete: inside a comment or regex, or right after a value where only `,` fits.
        case none
    }

    public var position: Position
    /// Keys of the enclosing objects, outermost first. For `{ a: { b: { |` it's `["a", "b"]`; operator keys
    /// are kept (`{ $and: [ { |` gives `["$and"]`).
    public var path: [String]
    /// In value position directly inside an object: the key whose value is being typed.
    public var key: String?
    /// What has been typed of the current word or string (without the opening quote).
    public var partial: String
    /// UTF-16 range of `partial`, to replace with the chosen completion.
    public var replacementRange: Range<Int>
    /// The cursor is inside a quoted string (a quoted key or a string value).
    public var isInString: Bool

    /// `path` plus `key` without `$`-operators: the document field the cursor refers to. For
    /// `{ $and: [ { age: { $gt: |` it's `["age"]`.
    public var fieldPath: [String] {
        (path + (key.map { [$0] } ?? [])).filter { !$0.hasPrefix("$") }
    }

    public init(
        position: Position, path: [String] = [], key: String? = nil, partial: String = "",
        replacementRange: Range<Int>, isInString: Bool = false
    ) {
        self.position = position
        self.path = path
        self.key = key
        self.partial = partial
        self.replacementRange = replacementRange
        self.isInString = isInString
    }
}

public enum ShellCompletion {
    private enum ObjectState {
        case expectKey, expectColon, expectValue, afterValue
    }

    private enum Frame {
        case object(key: String?, state: ObjectState)
        case array
        case call
    }

    /// The completion context at `cursor` (a UTF-16 offset, clamped to the text).
    public static func context(in text: String, cursor: Int) -> ShellCompletionContext {
        var scanner = ShellScanner(text)
        let cursor = min(max(cursor, 0), scanner.units.count)
        var stack: [Frame] = []
        var partialToken: RawToken?

        func setTopState(_ transform: (String?, ObjectState) -> (String?, ObjectState)) {
            guard case .object(let key, let state)? = stack.last else { return }
            let (newKey, newState) = transform(key, state)
            stack[stack.count - 1] = .object(key: newKey, state: newState)
        }
        func valueCompleted() {
            setTopState { key, state in state == .expectValue ? (key, .afterValue) : (key, state) }
        }
        func pop(_ matches: (Frame) -> Bool) {
            guard let index = stack.lastIndex(where: matches) else { return }
            stack.removeSubrange(index...)
            valueCompleted()
        }

        while true {
            let token = scanner.next()
            guard token.kind != .end, token.range.lowerBound < cursor else { break }
            if token.range.upperBound >= cursor, isPartial(token, cursor: cursor, units: scanner.units) {
                partialToken = token
                break
            }
            switch token.kind {
            case .punctuation(0x7B): stack.append(.object(key: nil, state: .expectKey))
            case .punctuation(0x5B): stack.append(.array)
            case .punctuation(0x28): stack.append(.call)
            case .punctuation(0x7D): pop { if case .object = $0 { true } else { false } }
            case .punctuation(0x5D): pop { if case .array = $0 { true } else { false } }
            case .punctuation(0x29): pop { if case .call = $0 { true } else { false } }
            case .punctuation(0x3A):
                setTopState { key, state in state == .expectColon ? (key, .expectValue) : (key, state) }
            case .punctuation(0x2C):
                setTopState { _, _ in (nil, .expectKey) }
            case .word, .string, .number, .regex:
                if token.kind == .word, token.text == "new" { break }
                setTopState { key, state in
                    switch state {
                    case .expectKey: (keyText(token, units: scanner.units), .expectColon)
                    case .expectValue: (key, .afterValue)
                    default: (key, state)
                    }
                }
            default:
                break
            }
        }

        var position: ShellCompletionContext.Position
        var key: String?
        switch stack.last {
        case .object(_, .expectKey)?: position = .key
        case .object(let k, .expectValue)?:
            position = .value
            key = k
        case .object?: position = .none
        default: position = .value
        }
        let frames =
            stack.last.map { frame -> ArraySlice<Frame> in
                if case .object = frame { return stack.dropLast() }
                return stack[...]
            } ?? []
        let path = frames.compactMap { frame -> String? in
            if case .object(let k, _) = frame { return k }
            return nil
        }

        var partial = ""
        var replacement = cursor..<cursor
        var inString = false
        if let token = partialToken {
            let first = scanner.units[token.range.lowerBound]
            if token.kind == .comment || token.kind == .regex || first == 0x2F {
                position = .none
            } else if first == 0x22 || first == 0x27 {
                inString = true
                replacement = token.range.lowerBound + 1..<cursor
            } else {
                replacement = token.range.lowerBound..<cursor
            }
            partial = scanner.string(replacement)
        }
        if position != .value { key = nil }
        return ShellCompletionContext(
            position: position, path: path, key: key, partial: partial, replacementRange: replacement,
            isInString: inString)
    }

    /// Whether the cursor sits inside (or at the end of a word in) `token`, which starts before it.
    private static func isPartial(_ token: RawToken, cursor: Int, units: [UInt16]) -> Bool {
        switch token.kind {
        case .punctuation: return false
        case .string, .regex: return cursor < token.range.upperBound  // after the closing quote/slash: done
        case .comment:
            // A line comment runs to the end of the line, so the cursor at its end is still inside it.
            return cursor < token.range.upperBound || units[token.range.lowerBound + 1] == 0x2F
        default: return true
        }
    }

    private static func keyText(_ token: RawToken, units: [UInt16]) -> String? {
        switch token.kind {
        case .word, .string: token.text
        case .number: String(decoding: units[token.range], as: UTF16.self)
        default: nil
        }
    }
}
