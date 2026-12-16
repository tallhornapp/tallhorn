import BSONCore

/// Which query-bar field is being completed (QRY-01).
public enum QueryFieldKind: Sendable, Hashable, CaseIterable {
    case filter, projection, sort, collation
}

/// One autocomplete suggestion (QRY-03).
public struct CompletionItem: Sendable, Hashable, Identifiable {
    public enum Kind: Sendable, Hashable {
        case field, `operator`, constructor, value, keyword
    }

    /// What the list shows.
    public var label: String
    /// What replaces `replacementRange` when chosen (field names quoted when needed, values as literals).
    public var insertText: String
    public var kind: Kind
    /// Secondary text, e.g. the type summary "string 80% · int32 20%".
    public var detail: String?
    /// UTF-16 range of the query text to replace.
    public var replacementRange: Range<Int>

    public init(label: String, insertText: String, kind: Kind, detail: String? = nil, replacementRange: Range<Int>) {
        self.label = label
        self.insertText = insertText
        self.kind = kind
        self.detail = detail
        self.replacementRange = replacementRange
    }

    public var id: String { "\(kind):\(insertText)" }
}

/// Query-bar autocomplete (QRY-03): field paths from a sampled schema, query operators, BSON constructors
/// and enum values, from the cursor context `ShellCompletion` reports.
///
/// Ranking: prefix matches before substring matches (case-insensitive), then by group (fields before
/// operators in key position; in value position the constructor for the field's dominant type, then its
/// enum values, then other constructors), then by weight (presence for fields, frequency for values), then
/// alphabetically. The exact word already typed is never suggested. Inside a string value, the field's string values
/// are suggested, completed inside the quotes; nothing is suggested inside other strings, comments or regexes, or
/// inside constructor calls.
public enum QueryCompletion {
    public static func suggestions(
        in text: String, cursor: Int, field: QueryFieldKind, schema: CollectionSchema? = nil
    ) -> [CompletionItem] {
        let context = ShellCompletion.context(in: text, cursor: cursor)
        guard !context.isInString else {
            // Typing the quote first is the common habit (QA F-M6-2: `status: "p` offered nothing).
            guard field == .filter, context.position == .value, takesFieldValues(context) else { return [] }
            let fieldSchema = (schema ?? .empty)[context.fieldPath.joined(separator: ".")]
            let typed = context.replacementRange
            // Inside a finished string, a suggestion replaces the rest of it too, up to its closing quote (QA review
            // D5: completing "pai|d" gave "paid"d").
            let end = closingQuote(in: text, after: typed)
            return rank(
                stringValues(of: fieldSchema, in: text, after: typed, closes: end != nil), partial: context.partial,
                range: typed.lowerBound..<(end ?? typed.upperBound))
        }
        let candidates: [Candidate]
        switch context.position {
        case .key: candidates = keyCandidates(context, field: field, schema: schema ?? .empty)
        case .value:
            guard !isInsideCall(text, before: context.replacementRange.lowerBound) else { return [] }
            candidates = valueCandidates(context, field: field, schema: schema ?? .empty)
        case .none: return []
        }
        return rank(candidates, partial: context.partial, range: context.replacementRange)
    }

    // MARK: - Vocabulary

    static let topLevelOperators = ["$and", "$or", "$nor", "$expr", "$text", "$comment"]
    static let logicalOperators = ["$and", "$or", "$nor"]
    static let fieldOperators = [
        "$eq", "$ne", "$gt", "$gte", "$lt", "$lte", "$in", "$nin", "$exists", "$type", "$regex", "$elemMatch",
        "$size", "$all", "$not", "$mod",
    ]
    static let projectionOperators = ["$slice", "$elemMatch", "$meta"]
    static let comparisonOperators: Set<String> = ["$eq", "$ne", "$gt", "$gte", "$lt", "$lte"]
    static let listOperators: Set<String> = ["$in", "$nin", "$all"]

    static let collationValues: [String: [String]] = [
        "locale": [#""simple""#, #""en""#],
        "caseLevel": ["true", "false"],
        "caseFirst": [#""upper""#, #""lower""#, #""off""#],
        "strength": ["1", "2", "3", "4", "5"],
        "numericOrdering": ["true", "false"],
        "alternate": [#""non-ignorable""#, #""shifted""#],
        "maxVariable": [#""punct""#, #""space""#],
        "backwards": ["true", "false"],
        "normalization": ["true", "false"],
    ]
    static let collationKeys = [
        "locale", "caseLevel", "caseFirst", "strength", "numericOrdering", "alternate", "maxVariable", "backwards",
        "normalization",
    ]

    /// A shell constructor and the field types it builds.
    struct Constructor {
        let label: String
        let insertText: String
        let types: Set<FieldType>
        let kind: CompletionItem.Kind
    }

    static let constructors = [
        Constructor(label: "ObjectId(…)", insertText: "ObjectId(", types: [.objectId], kind: .constructor),
        Constructor(label: "ISODate(…)", insertText: "ISODate(", types: [.date], kind: .constructor),
        Constructor(label: "NumberLong(…)", insertText: "NumberLong(", types: [.int64], kind: .constructor),
        Constructor(label: "NumberDecimal(…)", insertText: "NumberDecimal(", types: [.decimal], kind: .constructor),
        Constructor(label: "NumberInt(…)", insertText: "NumberInt(", types: [.int32], kind: .constructor),
        Constructor(label: "UUID(…)", insertText: "UUID(", types: [.binary], kind: .constructor),
        Constructor(label: "/regex/", insertText: "/", types: [.regex, .string], kind: .constructor),
        Constructor(label: "true", insertText: "true", types: [.bool], kind: .keyword),
        Constructor(label: "false", insertText: "false", types: [.bool], kind: .keyword),
        Constructor(label: "null", insertText: "null", types: [.null], kind: .keyword),
    ]

    // MARK: - Candidates

    struct Candidate {
        var item: CompletionItem
        /// Lower ranks first, after match quality.
        var group: Int
        /// Higher ranks first within a group.
        var weight: Double
        /// Text matched against the typed word (defaults to the label).
        var matchText: String
    }

    static func candidate(
        _ label: String, insert: String? = nil, kind: CompletionItem.Kind, detail: String? = nil, group: Int,
        weight: Double = 0, match: String? = nil
    ) -> Candidate {
        Candidate(
            item: CompletionItem(
                label: label, insertText: insert ?? label, kind: kind, detail: detail, replacementRange: 0..<0),
            group: group, weight: weight, matchText: match ?? label)
    }

    static func keyCandidates(
        _ context: ShellCompletionContext, field: QueryFieldKind, schema: CollectionSchema
    ) -> [Candidate] {
        let fieldPath = context.fieldPath
        let last = context.path.last
        let fieldsAll = { fieldCandidates(schema.descendants(of: fieldPath), relativeTo: fieldPath) }
        let fieldsDirect = {
            fieldCandidates(schema.descendants(of: fieldPath, directOnly: true), relativeTo: fieldPath)
        }
        let operators = { (names: [String]) in names.map { candidate($0, kind: .operator, group: 1) } }

        switch field {
        case .filter:
            switch last {
            case nil: return fieldsAll() + operators(topLevelOperators)
            case let op? where logicalOperators.contains(op):
                return fieldsAll() + operators(fieldPath.isEmpty ? topLevelOperators : logicalOperators)
            case "$elemMatch": return fieldsAll() + operators(fieldOperators + logicalOperators)
            case "$not": return operators(fieldOperators)
            case let op? where op.hasPrefix("$"): return []
            default: return fieldsDirect() + operators(fieldOperators)
            }
        case .projection:
            switch last {
            case nil: return fieldsAll()
            case let op? where op.hasPrefix("$"): return []
            default: return fieldsDirect() + operators(projectionOperators)
            }
        case .sort:
            return last == nil ? fieldsAll() : []
        case .collation:
            return last == nil ? collationKeys.map { candidate($0, kind: .keyword, group: 0) } : []
        }
    }

    static func fieldCandidates(_ fields: [FieldSchema], relativeTo prefix: [String]) -> [Candidate] {
        fields.map { field in
            let relative = field.components.dropFirst(prefix.count).joined(separator: ".")
            return candidate(
                relative, insert: keyLiteral(relative), kind: .field, detail: fieldDetail(field), group: 0,
                weight: field.presence)
        }
    }

    /// "string 100% · in 10% of documents": the type shares alone read as "always there" (QA F-M9-5).
    static func fieldDetail(_ field: FieldSchema) -> String {
        let presence = FieldSchema.percent(field.presence)
        return field.typeSummary + " · "
            + String(localized: "queryCompletion.presence", defaultValue: "in \(presence) of documents")
    }

    static func valueCandidates(
        _ context: ShellCompletionContext, field: QueryFieldKind, schema: CollectionSchema
    ) -> [Candidate] {
        let keywords = { (words: [String]) in words.map { candidate($0, kind: .keyword, group: 0) } }
        switch field {
        case .filter:
            let fieldSchema = schema[context.fieldPath.joined(separator: ".")]
            let op: String? =
                if let key = context.key { key.hasPrefix("$") ? key : nil } else { context.path.last }
            switch op {
            case nil where context.key == nil: return []  // top level: only `{` fits
            case nil: return typedValues(for: fieldSchema)
            case let op? where comparisonOperators.contains(op): return typedValues(for: fieldSchema)
            // Inside the list (key is nil); as the operator's own value only `[` fits.
            case let op? where listOperators.contains(op):
                return context.key == nil ? typedValues(for: fieldSchema) : []
            case "$exists": return keywords(["true", "false"])
            case "$type": return typeAliases(for: fieldSchema)
            case "$regex": return constructors.filter { $0.types.contains(.regex) }.map(constructorCandidate(group: 0))
            case let op? where !op.hasPrefix("$"): return typedValues(for: fieldSchema)  // `{ tags: [ |`
            default: return []
            }
        case .projection:
            guard let key = context.key else { return [] }
            if key == "$meta" { return keywords([#""textScore""#, #""indexKey""#, #""searchScore""#]) }
            return key.hasPrefix("$") ? [] : keywords(["1", "0", "true", "false"])
        case .sort:
            guard let key = context.key, !key.hasPrefix("$"), context.path.isEmpty else { return [] }
            return keywords(["1", "-1"])
        case .collation:
            guard let key = context.key, context.path.isEmpty else { return [] }
            return keywords(collationValues[key] ?? [])
        }
    }

    /// Whether the field's own values fit at the cursor (rather than a `$type` alias, `true`/`false` for `$exists`, or
    /// nothing at all at the top level).
    static func takesFieldValues(_ context: ShellCompletionContext) -> Bool {
        let op: String? = if let key = context.key { key.hasPrefix("$") ? key : nil } else { context.path.last }
        switch op {
        case nil: return context.key != nil
        case let op? where comparisonOperators.contains(op): return true
        case let op? where listOperators.contains(op): return context.key == nil
        case let op?: return !op.hasPrefix("$")
        }
    }

    /// Where the string the cursor is in ends: the index of its closing quote, or nil when it isn't closed on its
    /// line. `typed` is what's typed after the opening quote, up to the cursor.
    static func closingQuote(in text: String, after typed: Range<Int>) -> Int? {
        let units = Array(text.utf16)
        guard typed.lowerBound > 0, typed.lowerBound - 1 < units.count else { return nil }
        let quote = units[typed.lowerBound - 1]
        var index = typed.upperBound
        while index < units.count {
            switch units[index] {
            case quote: return index
            case 0x5C: index += 2  // a backslash escapes what follows
            case 0x0A, 0x0D: return nil  // a string doesn't go past its line
            default: index += 1
            }
        }
        return nil
    }

    /// The field's string values, to complete inside the string being typed: the text after its opening quote, with
    /// the closing quote added unless the string is closed already (`closes`). `range` is what's typed after the
    /// quote.
    static func stringValues(of field: FieldSchema?, in text: String, after range: Range<Int>, closes: Bool)
        -> [Candidate]
    {
        let units = Array(text.utf16)
        guard range.lowerBound > 0, range.lowerBound - 1 < units.count else { return [] }
        let quote = units[range.lowerBound - 1]
        let quoteText = String(utf16CodeUnits: [quote], count: 1)
        let strings = (field?.enumValues ?? []).compactMap { value -> String? in
            if case .string(let string) = value { string } else { nil }
        }
        return strings.enumerated().map { index, string in
            candidate(
                valueLiteral(.string(string)), insert: escaped(string, quote: quote) + (closes ? "" : quoteText),
                kind: .value, detail: FieldType.string.rawValue, group: 1, weight: Double(strings.count - index),
                match: string)
        }
    }

    /// `string` as the inside of a string literal quoted with `quote`: backslashes and that quote escaped, and line
    /// breaks, other control characters and U+2028/U+2029 written as escapes, so the text still parses.
    static func escaped(_ string: String, quote: UInt16) -> String {
        var result = ""
        for scalar in string.unicodeScalars {
            switch scalar {
            case "\\": result += "\\\\"
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            case _ where scalar.value == UInt32(quote): result += "\\" + String(scalar)
            case _ where scalar.value < 0x20 || scalar.value == 0x2028 || scalar.value == 0x2029:
                result += String(format: "\\u%04X", scalar.value)
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    /// Enum values of the field, plus constructors (the one for the field's dominant type first).
    static func typedValues(for field: FieldSchema?) -> [Candidate] {
        let dominant = field?.dominantType ?? field?.arrayElementTypes.first?.type
        var result: [Candidate] = []
        let values = field?.enumValues ?? []
        for (index, value) in values.enumerated() {
            let literal = valueLiteral(value)
            let match: String = if case .string(let string) = value { string } else { literal }
            result.append(
                candidate(
                    literal, kind: .value, detail: FieldType(value).rawValue, group: 1,
                    weight: Double(values.count - index), match: match))
        }
        for constructor in constructors {
            let preferred = dominant.map(constructor.types.contains) ?? false
            // A regex only fits strings when nothing better is known, so don't promote it for string fields.
            let promoted = preferred && !(dominant == .string && constructor.insertText == "/")
            result.append(constructorCandidate(group: promoted ? 0 : 2)(constructor))
        }
        return result
    }

    /// Constructors keep their declared order (most common first) within a group.
    static func constructorCandidate(group: Int) -> (Constructor) -> Candidate {
        { constructor in
            let order = constructors.firstIndex { $0.insertText == constructor.insertText } ?? 0
            return candidate(
                constructor.label, insert: constructor.insertText, kind: constructor.kind, group: group,
                weight: Double(constructors.count - order),
                match: constructor.insertText == "/" ? constructor.label : constructor.insertText)
        }
    }

    /// `$type` aliases as string literals; types seen at the field come first.
    static func typeAliases(for field: FieldSchema?) -> [Candidate] {
        let seen = (field?.types ?? []).filter { $0.type != .array } + (field?.arrayElementTypes ?? [])
        var aliases = FieldType.allCases.map(\.queryAlias) + ["number"]
        aliases.removeAll { alias in seen.contains { $0.type.queryAlias == alias } }
        let seenAliases = seen.map(\.type.queryAlias).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        return seenAliases.enumerated().map { index, alias in
            candidate(
                ShellSyntax.quoted(alias), kind: .value, group: 0, weight: Double(seenAliases.count - index),
                match: alias)
        } + aliases.map { candidate(ShellSyntax.quoted($0), kind: .value, group: 1, match: $0) }
    }

    // MARK: - Ranking

    static func rank(_ candidates: [Candidate], partial: String, range: Range<Int>) -> [CompletionItem] {
        let needle = partial.lowercased()
        var seen = Set<String>()
        let scored = candidates.compactMap { candidate -> (Candidate, Int)? in
            guard candidate.item.insertText != partial, seen.insert(candidate.item.id).inserted else { return nil }
            guard let quality = matchQuality(candidate.matchText.lowercased(), needle) else { return nil }
            return (candidate, quality)
        }
        return
            scored
            .sorted { lhs, rhs in
                let (a, qa) = lhs
                let (b, qb) = rhs
                if qa != qb { return qa < qb }
                if a.group != b.group { return a.group < b.group }
                if a.weight != b.weight { return a.weight > b.weight }
                let (la, lb) = (a.item.label.lowercased(), b.item.label.lowercased())
                return la != lb ? la < lb : a.item.label < b.item.label
            }
            .map { candidate, _ in
                var item = candidate.item
                item.replacementRange = range
                return item
            }
    }

    /// 0 = prefix, 1 = substring, nil = no match. Operators also match without their `$`.
    static func matchQuality(_ text: String, _ needle: String) -> Int? {
        if needle.isEmpty || text.hasPrefix(needle) { return 0 }
        if text.hasPrefix("$"), !needle.hasPrefix("$"), text.dropFirst().hasPrefix(needle) { return 0 }
        return text.contains(needle) ? 1 : nil
    }

    // MARK: - Literals

    /// A key as the shell accepts it unquoted (identifier chars and dots), otherwise quoted.
    static func keyLiteral(_ key: String) -> String {
        let segments = key.split(separator: ".", omittingEmptySubsequences: false)
        let plain =
            !key.isEmpty
            && segments.allSatisfy { segment in
                guard let first = segment.unicodeScalars.first, !("0"..."9").contains(first) else { return false }
                return segment.unicodeScalars.allSatisfy { scalar in
                    ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar) || ("0"..."9").contains(scalar)
                        || scalar == "_" || scalar == "$"
                }
            }
        return plain ? key : ShellSyntax.quoted(key)
    }

    /// The value as shell syntax that parses back to the same BSON type.
    static func valueLiteral(_ value: BSONValue) -> String {
        ShellSyntax.render(value, style: .compact)
    }

    /// Whether the nearest non-space character before `offset` opens a call (`ObjectId(|`).
    static func isInsideCall(_ text: String, before offset: Int) -> Bool {
        let units = Array(text.utf16.prefix(offset))
        guard let last = units.last(where: { $0 != 0x20 && $0 != 0x09 && $0 != 0x0A && $0 != 0x0D }) else {
            return false
        }
        return last == 0x28
    }
}
