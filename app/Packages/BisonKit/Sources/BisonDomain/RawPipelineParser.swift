import BSONCore
import Foundation

/// Parses raw pipeline text into stages (AGG-07). See `PipelineDraft` for the format.
///
/// `ShellParser` validates the syntax and types; `ShellLexer` tokens locate each element's source so stage
/// bodies keep the text exactly as typed, and so comment runs between elements can be recognised as disabled
/// stages.
enum RawPipelineParser {
    /// One top-level array element as located in the source.
    struct Element {
        var range: Range<Int>
        /// UTF-16 column of the element's first character (its indentation).
        var column: Int
        /// Colons directly inside the element document: one per key.
        var keyCount = 0
        /// From just after the first key's colon to the end of the value (trailing comments included).
        var bodyStart: Int?
        var bodyEnd: Int?
    }

    /// Top-level elements and comment runs, in source order.
    enum Item {
        case element(Element)
        case comments([ShellToken])
    }

    /// - Parameter restoring: disabled stages `PipelineDraft.rawText` wrote into `text` (see `disabledStages`).
    static func parse(_ text: String, parser: ShellParser, restoring: [PipelineStage] = []) throws(PipelineParseError)
        -> [PipelineStage]
    {
        var dropped: [Range<Int>] = []
        return try parse(text, parser: parser, restoring: restoring, dropped: &dropped)
    }

    /// `parse`, also collecting the UTF-16 ranges of comments that are no stage, which the stages can't keep.
    static func parse(
        _ text: String, parser: ShellParser, restoring: [PipelineStage] = [], dropped: inout [Range<Int>]
    ) throws(PipelineParseError) -> [PipelineStage] {
        let values: [BSONValue]
        do throws(ShellParseError) {
            values = try parser.parseArray(text)
        } catch {
            throw PipelineParseError(message: error.message, range: error.range)
        }
        let units = Array(text.utf16)
        let items = scan(units, tokens: ShellLexer.tokens(in: text), lost: &dropped)
        let elements = items.compactMap { item -> Element? in
            if case .element(let element) = item { return element }
            return nil
        }
        guard elements.count == values.count else {
            // Unreachable for text the parser accepted; kept as a clear error rather than a crash.
            throw PipelineParseError(
                message: String(
                    localized: "rawPipelineParser.thePipelineCouldntBe",
                    defaultValue: "The pipeline couldn't be split into stages."), range: 0..<units.count)
        }

        // Longest first, so a stage whose comments start like a shorter one's isn't cut short.
        let rendered = restoring.map(RenderedStage.init).sorted { $0.lines.count > $1.lines.count }
        var stages: [PipelineStage] = []
        var elementIndex = 0
        for item in items {
            switch item {
            case .element(let element):
                let value = values[elementIndex]
                elementIndex += 1
                stages.append(try stage(from: element, value: value, units: units, enabled: true))
            case .comments(let tokens):
                stages += disabledStages(
                    in: tokens, units: units, parser: parser, restoring: rendered, dropped: &dropped)
            }
        }
        return stages
    }

    /// A disabled stage as `PipelineDraft.rawText` comments it out: the text of each `//` comment, after the `// `.
    struct RenderedStage {
        var stage: PipelineStage
        var lines: [String]

        init(_ stage: PipelineStage) {
            self.stage = stage
            let indent = PipelineDraft.indent
            lines = PipelineDraft.render(stage).components(separatedBy: "\n").map { line in
                line.hasPrefix(indent) ? String(line.dropFirst(indent.count)) : ""
            }
        }

        /// Whether `texts` starts with this stage's comments; the last may end with the comma between elements.
        func matches(_ texts: ArraySlice<String?>) -> Bool {
            guard texts.count >= lines.count else { return false }
            for (offset, line) in lines.enumerated() {
                guard let text = texts[texts.startIndex + offset] else { return false }
                guard text == line || (offset == lines.count - 1 && text == line + ",") else { return false }
            }
            return true
        }
    }

    /// A stage from an element: it must be a document with exactly one `$`-prefixed key.
    static func stage(from element: Element, value: BSONValue, units: [UInt16], enabled: Bool)
        throws(PipelineParseError) -> PipelineStage
    {
        let notAStage = PipelineParseError(
            message: String(
                localized: "rawPipelineParser.eachStageMustBe",
                defaultValue: "Each stage must be a document with one stage operator, like { $match: {} }."),
            range: element.range)
        guard case .document(let document) = value, element.keyCount == 1, document.count == 1,
            let key = document.keys.first, key.hasPrefix("$"), let start = element.bodyStart,
            let end = element.bodyEnd
        else { throw notAStage }
        let raw = String(decoding: units[start..<end], as: UTF16.self)
        let body = dedented(raw.drop { $0.isWhitespace }, by: element.column)
        return PipelineStage(operator: key, body: body, isEnabled: enabled)
    }

    /// Stages commented out between elements (AGG-07).
    ///
    /// The whole run is tried first (what `rawText` writes). Otherwise the run is split greedily: from each
    /// comment, Bison's own comments for a stage in `restoring` (unchanged since `rawText` wrote them) come back as
    /// that stage, even when its body doesn't parse, so a round trip through raw text never loses a disabled stage
    /// that was still being written. Failing that, the longest following stretch (up to `maxDisabledStageLines`
    /// comments) that is stage syntax becomes disabled stages, and a comment that starts no such stretch is prose
    /// and is dropped.
    static func disabledStages(
        in tokens: [ShellToken], units: [UInt16], parser: ShellParser, restoring: [RenderedStage] = []
    ) -> [PipelineStage] {
        var dropped: [Range<Int>] = []
        return disabledStages(in: tokens, units: units, parser: parser, restoring: restoring, dropped: &dropped)
    }

    static func disabledStages(
        in tokens: [ShellToken], units: [UInt16], parser: ShellParser, restoring: [RenderedStage] = [],
        dropped: inout [Range<Int>]
    ) -> [PipelineStage] {
        let lines = tokens.map { commentContent($0, units: units) }
        if let all = stages(inCommentLines: lines[...], parser: parser) { return all }
        let texts = tokens.map { lineCommentText($0, units: units) }
        var result: [PipelineStage] = []
        var start = 0
        while start < lines.count {
            if let rendered = restoring.first(where: { $0.matches(texts[start...]) }) {
                // A new id: the same stage may be commented out twice.
                result.append(
                    PipelineStage(operator: rendered.stage.operator, body: rendered.stage.body, isEnabled: false))
                start += rendered.lines.count
                continue
            }
            let longest = min(lines.count, start + maxDisabledStageLines)
            let found = (start + 1...longest).reversed().lazy.compactMap { end in
                stages(inCommentLines: lines[start..<end], parser: parser).map { (end, $0) }
            }.first
            if let (end, stages) = found {
                result += stages
                start = end
            } else {
                dropped.append(tokens[start].range)
                start += 1
            }
        }
        return result
    }

    /// Bounds the greedy split's search (it tries every stretch length up to this).
    static let maxDisabledStageLines = 64

    /// A comment's text without its delimiters, indented to the comment's column (so a stage commented out
    /// in place keeps its indentation). One space after `//` is part of the delimiter.
    static func commentContent(_ token: ShellToken, units: [UInt16]) -> String {
        let text = String(decoding: units[token.range], as: UTF16.self)
        let content: Substring
        if text.hasPrefix("//") {
            let rest = text.dropFirst(2)
            content = rest.hasPrefix(" ") ? rest.dropFirst() : rest
        } else {
            // A block comment (the lexer only produces `//` and `/* … */` comments; the parser rejects
            // unterminated ones).
            content = text.dropFirst(2).dropLast(2)
        }
        return String(repeating: " ", count: column(of: token.range.lowerBound, in: units)) + content
    }

    /// A `//` comment's text after the `//` and one space, wherever the comment sits; nil for block comments.
    static func lineCommentText(_ token: ShellToken, units: [UInt16]) -> String? {
        let text = String(decoding: units[token.range], as: UTF16.self)
        guard text.hasPrefix("//") else { return nil }
        let rest = text.dropFirst(2)
        return String(rest.hasPrefix(" ") ? rest.dropFirst() : rest)
    }

    /// The comment lines parsed as the elements of an array, when every element is a stage document.
    static func stages(inCommentLines lines: ArraySlice<String>, parser: ShellParser) -> [PipelineStage]? {
        let inner = "[\n" + lines.joined(separator: "\n") + "\n]"
        guard let values = try? parser.parseArray(inner), !values.isEmpty else { return nil }
        let innerUnits = Array(inner.utf16)
        let elements = scan(innerUnits, tokens: ShellLexer.tokens(in: inner)).compactMap { item -> Element? in
            if case .element(let element) = item { return element }
            return nil
        }
        guard elements.count == values.count else { return nil }
        var stages: [PipelineStage] = []
        for (element, value) in zip(elements, values) {
            guard let stage = try? stage(from: element, value: value, units: innerUnits, enabled: false) else {
                return nil
            }
            stages.append(stage)
        }
        return stages
    }

    /// Splits the outer array into elements and runs of comments. Assumes text `ShellParser` accepted.
    static func scan(_ units: [UInt16], tokens: [ShellToken]) -> [Item] {
        var lost: [Range<Int>] = []
        return scan(units, tokens: tokens, lost: &lost)
    }

    /// `scan`, also collecting comments no stage can keep: before or after the array, and inside a stage before its
    /// operator (QA review D6: they were dropped without a word).
    static func scan(_ units: [UInt16], tokens: [ShellToken], lost: inout [Range<Int>]) -> [Item] {
        var items: [Item] = []
        var depth = 0
        var comments: [ShellToken] = []
        var current: Element?

        func finishElement() {
            if let element = current { items.append(.element(element)) }
            current = nil
        }

        for token in tokens {
            let lower = token.range.lowerBound
            if token.kind == .comment {
                if depth == 1 {
                    // Outside any element's brackets: whatever element came before is complete.
                    finishElement()
                    comments.append(token)
                } else if depth >= 2, current?.bodyStart != nil {
                    current?.bodyEnd = token.range.upperBound
                } else {
                    lost.append(token.range)
                }
                continue
            }
            if !comments.isEmpty {
                items.append(.comments(comments))
                comments = []
            }
            let unit: UInt16? = token.kind == .punctuation ? units[lower] : nil
            if depth == 0 {
                if unit == ascii("[") { depth = 1 }
                continue
            }
            if depth == 1 {
                if unit == ascii(",") {
                    finishElement()
                    continue
                }
                if unit == ascii("]") {
                    finishElement()
                    depth = 0
                    continue
                }
                if current == nil { current = Element(range: lower..<lower, column: column(of: lower, in: units)) }
            }
            let isOpen = unit == ascii("{") || unit == ascii("[") || unit == ascii("(")
            let isClose = unit == ascii("}") || unit == ascii("]") || unit == ascii(")")
            if isClose { depth -= 1 }
            if depth == 2, unit == ascii(":") {
                current?.keyCount += 1
                if current?.bodyStart == nil { current?.bodyStart = token.range.upperBound }
            } else if depth >= 2, current?.bodyStart != nil, !(depth == 2 && unit == ascii(",")) {
                current?.bodyEnd = token.range.upperBound
            }
            if isOpen { depth += 1 }
            if let start = current?.range.lowerBound { current?.range = start..<token.range.upperBound }
        }
        return items
    }

    static func ascii(_ character: Character) -> UInt16 {
        UInt16(character.asciiValue ?? 0)
    }

    /// UTF-16 offset of `offset` from the start of its line.
    static func column(of offset: Int, in units: [UInt16]) -> Int {
        var start = offset
        while start > 0, units[start - 1] != ascii("\n") { start -= 1 }
        return offset - start
    }

    /// Removes up to `width` leading spaces or tabs from every line after the first.
    static func dedented(_ text: Substring, by width: Int) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false).enumerated().map { offset, line in
            guard offset > 0 else { return String(line) }
            let removable = line.prefix(width).prefix { $0 == " " || $0 == "\t" }.count
            return String(line.dropFirst(removable))
        }.joined(separator: "\n")
    }
}
