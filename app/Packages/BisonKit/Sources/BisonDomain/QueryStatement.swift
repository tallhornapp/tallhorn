import BSONCore
import Foundation

/// The parts of a `find`: what the query bar's fields hold (QRY-01), as values.
public struct FindParts: Hashable, Sendable {
    public var filter: BSONDocument
    public var projection: BSONDocument?
    public var sort: BSONDocument?
    public var collation: BSONDocument?
    public var skip: Int
    /// nil = no limit (the builder still pages its results).
    public var limit: Int?

    public init(
        filter: BSONDocument = [:], projection: BSONDocument? = nil, sort: BSONDocument? = nil,
        collation: BSONDocument? = nil, skip: Int = 0, limit: Int? = nil
    ) {
        self.filter = filter
        self.projection = projection
        self.sort = sort
        self.collation = collation
        self.skip = skip
        self.limit = limit
    }
}

/// One query written in the Query Builder (QRY-09): a mongosh statement such as
/// `db.orders.find({…}).sort({…}).limit(10)`, `db.orders.aggregate([…])`, `countDocuments` or `distinct`, or a bare
/// `{…}` filter / `[…]` pipeline for the collection chosen in the builder. `collection` is nil for the bare forms.
/// It only reads, apart from a pipeline with `$out`/`$merge` (see `writesData`).
public enum QueryStatement: Hashable, Sendable {
    case find(collection: String?, FindParts)
    case aggregate(collection: String?, pipeline: [BSONDocument])
    case count(collection: String?, filter: BSONDocument)
    case distinct(collection: String?, field: String, filter: BSONDocument)

    /// The collection the statement names, if any.
    public var collection: String? {
        switch self {
        case .find(let collection, _), .aggregate(let collection, _), .count(let collection, _),
            .distinct(let collection, _, _):
            collection
        }
    }

    /// Whether running it would write (`$out` / `$merge`, at any depth). The Query Builder asks for confirmation before
    /// running one (QRY-09); dashboards and agents refuse them.
    public var writesData: Bool {
        guard case .aggregate(_, let pipeline) = self else { return false }
        return !SafetyValidator.writeStages(in: pipeline, database: "").isEmpty
    }

    /// The database operation this is, for policy checks (`SafetyValidator`, agent redaction). `database` and the
    /// fallback collection come from the builder or the tool call.
    public func operation(database: String, collection fallback: String) -> DatabaseOperation {
        let namespace = MongoNamespace(database: database, collection: collection ?? fallback)
        switch self {
        case .find(_, let parts):
            return .find(namespace, filter: parts.filter, projection: parts.projection, sort: parts.sort)
        case .aggregate(_, let pipeline):
            return .aggregate(namespace, pipeline: pipeline)
        case .count(_, let filter):
            return .count(namespace, filter: filter)
        case .distinct(_, let field, let filter):
            return .distinct(namespace, field: field, filter: filter)
        }
    }

    /// mongosh text for this statement on `collection` (the statement's own collection wins).
    public func rendered(collection fallback: String) -> String {
        let name = collection ?? fallback
        let target =
            Self.isIdentifier(name) ? "db.\(name)" : "db.getCollection(\(ShellSyntax.quoted(name)))"
        func doc(_ document: BSONDocument) -> String { ShellSyntax.render(document, style: .compact) }
        switch self {
        case .find(_, let parts):
            var text = "\(target).find(\(doc(parts.filter))"
            if let projection = parts.projection { text += ", \(doc(projection))" }
            text += ")"
            if let sort = parts.sort { text += ".sort(\(doc(sort)))" }
            if parts.skip > 0 { text += ".skip(\(parts.skip))" }
            if let limit = parts.limit { text += ".limit(\(limit))" }
            if let collation = parts.collation { text += ".collation(\(doc(collation)))" }
            return text
        case .aggregate(_, let pipeline):
            return "\(target).aggregate([\(pipeline.map(doc).joined(separator: ", "))])"
        case .count(_, let filter):
            return "\(target).countDocuments(\(doc(filter)))"
        case .distinct(_, let field, let filter):
            return "\(target).distinct(\(ShellSyntax.quoted(field)), \(doc(filter)))"
        }
    }

    static func isIdentifier(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first,
            first == "_" || ("a"..."z").contains(first) || ("A"..."Z").contains(first)
        else { return false }
        return name.unicodeScalars.allSatisfy {
            $0 == "_" || ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0)
        }
    }
}

/// Why builder text isn't a query Bison can run, with the UTF-16 offset to underline.
public struct QueryStatementError: Error, Hashable, Sendable {
    public let message: String
    public let offset: Int

    public init(message: String, offset: Int) {
        self.message = message
        self.offset = offset
    }
}

/// Parses Query Builder text into a `QueryStatement`. Values inside the arguments use the shell syntax of the query
/// bar (`ObjectId(…)`, `ISODate(…)`, unquoted keys, comments…), parsed by `ShellParser`.
///
/// Write methods are refused (the Query Builder runs such text as a script, which asks before writing; dashboards and
/// agents only read), and so is anything Bison can't honour, such as `hint()` or an options argument: nothing in the
/// text is silently ignored.
public enum QueryStatementParser {
    static let writeMethods: Set<String> = [
        "insert", "insertOne", "insertMany", "update", "updateOne", "updateMany", "replaceOne", "remove",
        "deleteOne", "deleteMany", "findOneAndUpdate", "findOneAndReplace", "findOneAndDelete", "findAndModify",
        "bulkWrite", "drop", "createIndex", "createIndexes", "dropIndex", "dropIndexes", "renameCollection",
    ]

    /// `batchSize` and `comment` change how results travel, not which come back, so they're accepted and have no
    /// effect (Bison reads a page at a time and tags every operation with its own comment). `maxTimeMS`, `hint` and
    /// `allowDiskUse` would change what runs, so they're refused like any unknown method.
    static let findChainMethods: Set<String> = [
        "sort", "projection", "project", "collation", "skip", "limit", "batchSize", "comment",
    ]

    /// The keys an options argument (`aggregate(pipeline, options)`, `find(filter, projection, options)`, …) may
    /// have, for the same reason as `batchSize()` and `comment()`.
    static let ignorableOptions: Set<String> = ["batchSize", "comment"]

    public static func parse(_ text: String) throws(QueryStatementError) -> QueryStatement {
        let units = Array(text.utf16)
        let tokens = ShellLexer.tokens(in: text).filter { $0.kind != .comment }
        guard let first = tokens.first else { return .find(collection: nil, FindParts()) }
        let parser = ShellParser()
        let firstText = substring(units, first.range)
        if firstText == "{" {
            do throws(ShellParseError) {
                return .find(collection: nil, FindParts(filter: try parser.parseDocument(text)))
            } catch {
                throw QueryStatementError(
                    message: String(
                        localized: "queryStatement.filterInvalid",
                        defaultValue: "The filter isn't valid: \(error.message)"),
                    offset: error.offset)
            }
        }
        if firstText == "[" {
            return .aggregate(collection: nil, pipeline: try pipeline(text, offset: 0, parser: parser))
        }
        return try statement(units: units, tokens: tokens, parser: parser)
    }

    // MARK: mongosh statements

    private struct Call {
        var name: String
        var arguments: String
        var offset: Int
    }

    /// The collection a single mongosh statement names, whatever method it calls (`db.orders.deleteMany({})` names
    /// orders, though `parse` refuses it), or nil for anything else: a bare filter or pipeline, several statements, or
    /// text that isn't a statement.
    public static func namedCollection(in text: String) -> String? {
        let units = Array(text.utf16)
        let tokens = ShellLexer.tokens(in: text).filter { $0.kind != .comment }
        guard let first = tokens.first, !["{", "["].contains(substring(units, first.range)) else { return nil }
        return try? receiver(units: units, tokens: tokens, parser: ShellParser()).collection
    }

    private static func statement(units: [UInt16], tokens: [ShellToken], parser: ShellParser)
        throws(QueryStatementError) -> QueryStatement
    {
        let (collection, chain) = try receiver(units: units, tokens: tokens, parser: parser)
        return try build(collection: collection, chain: chain, parser: parser)
    }

    /// The collection a statement calls methods on, and those calls (names normalised).
    private static func receiver(units: [UInt16], tokens: [ShellToken], parser: ShellParser)
        throws(QueryStatementError) -> (collection: String, chain: [Call])
    {
        // Split into `head(args).method(args)…` at top-level parentheses. `tokens` has no comments, and strings and
        // regexes are their own tokens, so parentheses inside them don't count. A call's name is its tokens joined:
        // whitespace and comments between them (`db.orders\n  .find`) are never part of a name.
        var calls: [Call] = []
        var nameStart = 0
        var index = 0
        while index < tokens.count {
            let token = tokens[index]
            let tokenText = substring(units, token.range)
            if tokenText == "(" {
                var depth = 1
                var close = index + 1
                while close < tokens.count {
                    let inner = substring(units, tokens[close].range)
                    if tokens[close].kind == .punctuation || tokens[close].kind == .invalid {
                        if inner == "(" { depth += 1 }
                        if inner == ")" { depth -= 1 }
                    }
                    if depth == 0 { break }
                    close += 1
                }
                guard close < tokens.count else {
                    throw QueryStatementError(
                        message: String(
                            localized: "queryStatement.unclosedParenthesis", defaultValue: "A “(” is never closed."),
                        offset: token.range.lowerBound)
                }
                let name = tokens[nameStart..<index]
                let arguments = string(units, token.range.upperBound..<tokens[close].range.lowerBound)
                calls.append(
                    Call(
                        name: joined(name, units), arguments: arguments,
                        offset: name.first?.range.lowerBound ?? token.range.lowerBound))
                nameStart = close + 1
                index = close + 1
                continue
            }
            index += 1
        }
        // After the last call only a semicolon may follow; before any call, the whole text is the head.
        let rest = tokens[nameStart...]
        let restText = joined(rest, units)
        guard restText.isEmpty || restText == ";" || calls.isEmpty else {
            throw QueryStatementError(message: Self.oneStatement, offset: rest.first?.range.lowerBound ?? 0)
        }
        guard !calls.isEmpty else {
            guard restText.hasPrefix("db.") || restText.hasPrefix("db[") else { throw notAStatement }
            throw QueryStatementError(
                message: String(
                    localized: "queryStatement.callAMethod",
                    defaultValue: "Call a method on the collection, such as find() or aggregate()."), offset: 0)
        }

        // The head: `db.<name>.<method>`, `db['name'].<method>` or `db.getCollection("name")` + `.method(…)`.
        let head = calls[0].name
        guard head.hasPrefix("db.") || head.hasPrefix("db[") else { throw notAStatement }
        var collection: String
        var chain: [Call]
        if head == "db.getCollection" {
            guard case .string(let name)? = try arguments(calls[0], parser: parser).first else {
                throw QueryStatementError(
                    message: String(
                        localized: "queryStatement.getCollectionNeedsName",
                        defaultValue: "getCollection needs the collection name as a string."), offset: calls[0].offset)
            }
            collection = name
            chain = Array(calls.dropFirst())
            guard let method = chain.first else {
                throw QueryStatementError(
                    message: String(
                        localized: "queryStatement.callAMethod",
                        defaultValue: "Call a method on the collection, such as find() or aggregate()."), offset: 0)
            }
            chain[0].name = try methodName(method)
        } else if head.hasPrefix("db[") {
            guard let close = head.lastIndex(of: "]"), let dot = head[close...].firstIndex(of: ".") else {
                throw notAStatement
            }
            let quoted = head[head.index(head.startIndex, offsetBy: 3)..<close]
            guard case .string(let name)? = try? parser.parseValue(String(quoted)) else { throw notAStatement }
            collection = name
            chain = calls
            chain[0].name = String(head[head.index(after: dot)...])
        } else {
            let path = head.dropFirst(3)
            guard let dot = path.lastIndex(of: ".") else {
                throw QueryStatementError(
                    message: String(
                        localized: "queryStatement.callAMethod",
                        defaultValue: "Call a method on the collection, such as find() or aggregate()."), offset: 0)
            }
            collection = String(path[..<dot])
            chain = calls
            chain[0].name = String(path[path.index(after: dot)...])
        }
        guard !collection.isEmpty else { throw notAStatement }
        for index in chain.indices.dropFirst() { chain[index].name = try methodName(chain[index]) }
        return (collection, chain)
    }

    private static func build(collection: String, chain: [Call], parser: ShellParser) throws(QueryStatementError)
        -> QueryStatement
    {
        let method = chain[0]
        let args = try arguments(method, parser: parser)
        try refuseWrites(method)
        switch method.name {
        case "find", "findOne":
            try checkOptions(args, at: 2, call: method)
            var parts = FindParts(
                filter: try document(args, at: 0, what: "filter", call: method) ?? [:],
                projection: try document(args, at: 1, what: "projection", call: method))
            for call in chain.dropFirst() {
                try refuseWrites(call)
                guard findChainMethods.contains(call.name) else { throw unsupported(call) }
                let values = try arguments(call, parser: parser)
                switch call.name {
                case "sort": parts.sort = try document(values, at: 0, what: "sort", call: call)
                case "projection", "project":
                    parts.projection = try document(values, at: 0, what: "projection", call: call)
                case "collation": parts.collation = try document(values, at: 0, what: "collation", call: call)
                case "skip": parts.skip = try number(values, call: call)
                case "limit":
                    // As in mongosh, `limit(0)` means no limit.
                    let limit = try number(values, call: call)
                    parts.limit = limit == 0 ? nil : limit
                default: break  // batchSize, comment
                }
            }
            // findOne reads one document whatever the chain says.
            if method.name == "findOne" { parts.limit = 1 }
            return .find(collection: collection, parts)
        case "aggregate":
            try onlyCall(chain)
            guard case .array(let stages)? = args.first else {
                throw QueryStatementError(
                    message: String(
                        localized: "queryStatement.aggregateNeedsPipeline",
                        defaultValue: "aggregate needs a pipeline: an array of stages."), offset: method.offset)
            }
            try checkOptions(args, at: 1, call: method)
            return .aggregate(
                collection: collection, pipeline: try pipelineStages(stages.values, offset: method.offset))
        case "countDocuments", "count":
            try onlyCall(chain)
            try checkOptions(args, at: 1, call: method)
            return .count(
                collection: collection, filter: try document(args, at: 0, what: "filter", call: method) ?? [:])
        case "distinct":
            try onlyCall(chain)
            guard case .string(let field)? = args.first, !field.isEmpty else {
                throw QueryStatementError(
                    message: String(
                        localized: "queryStatement.distinctNeedsField",
                        defaultValue: "distinct needs a field name, such as distinct(\"status\")."),
                    offset: method.offset)
            }
            try checkOptions(args, at: 2, call: method)
            return .distinct(
                collection: collection, field: field,
                filter: try document(args, at: 1, what: "filter", call: method) ?? [:])
        default:
            throw unsupported(method)
        }
    }

    /// Refuses an options argument at `index` (the method's last one) unless every key is one Bison can ignore, and
    /// any argument after it, so nothing the text asks for is silently left out.
    private static func checkOptions(_ values: [BSONValue], at index: Int, call: Call) throws(QueryStatementError) {
        guard values.count <= index + 1 else {
            throw QueryStatementError(
                message: String(
                    localized: "queryStatement.tooManyArguments",
                    defaultValue: "\(call.name)() takes at most \(index + 1) arguments."),
                offset: call.offset)
        }
        guard let options = try document(values, at: index, what: "options", call: call) else { return }
        let refused = options.keys.filter { !ignorableOptions.contains($0) }
        guard refused.isEmpty else {
            throw QueryStatementError(
                message: String(
                    localized: "queryStatement.optionsUnsupported",
                    defaultValue:
                        "\(call.name)() options aren't supported here: \(refused.joined(separator: ", ")). Remove them to run the query."
                ),
                offset: call.offset)
        }
    }

    // MARK: Helpers

    private static var oneStatement: String {
        String(localized: "queryStatement.oneStatement", defaultValue: "Write one statement at a time.")
    }

    private static let notAStatement = QueryStatementError(
        message: String(
            localized: "queryStatement.notAStatement",
            defaultValue:
                "Start with db.<collection>.find(…) or aggregate(…), or write a filter { … } or a pipeline [ … ]."),
        offset: 0)

    private static func unsupported(_ call: Call) -> QueryStatementError {
        QueryStatementError(
            message: String(
                localized: "queryStatement.unsupportedMethod",
                defaultValue:
                    "\(call.name)() isn't supported here. Use find() with sort/skip/limit/projection/collation, aggregate(), countDocuments() or distinct()."
            ),
            offset: call.offset)
    }

    /// Dashboards and agents see this; the Query Builder runs the text as a script instead, which asks first (QRY-09).
    private static func refuseWrites(_ call: Call) throws(QueryStatementError) {
        guard writeMethods.contains(call.name) else { return }
        throw QueryStatementError(
            message: String(
                localized: "queryStatement.writeRefused",
                defaultValue: "\(call.name)() writes data. Only queries that read can run here."),
            offset: call.offset)
    }

    private static func onlyCall(_ chain: [Call]) throws(QueryStatementError) {
        if let extra = chain.dropFirst().first { throw unsupported(extra) }
    }

    private static func methodName(_ call: Call) throws(QueryStatementError) -> String {
        let name = call.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.hasPrefix("."), name.count > 1 else {
            throw QueryStatementError(message: Self.oneStatement, offset: call.offset)
        }
        return String(name.dropFirst()).trimmingCharacters(in: .whitespaces)
    }

    private static func arguments(_ call: Call, parser: ShellParser) throws(QueryStatementError) -> [BSONValue] {
        guard !call.arguments.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        do throws(ShellParseError) {
            return try parser.parseArray("[" + call.arguments + "]")
        } catch {
            let name = call.name.trimmingCharacters(in: .punctuationCharacters)
            let message =
                ["find", "findOne", "countDocuments", "count"].contains(name)
                ? String(
                    localized: "queryStatement.filterInvalid", defaultValue: "The filter isn't valid: \(error.message)")
                : String(
                    localized: "queryStatement.argumentsInvalid",
                    defaultValue: "The arguments of \(name)() aren't valid: \(error.message)")
            throw QueryStatementError(message: message, offset: call.offset)
        }
    }

    private static func document(_ values: [BSONValue], at index: Int, what: String, call: Call)
        throws(QueryStatementError) -> BSONDocument?
    {
        guard index < values.count else { return nil }
        guard case .document(let document) = values[index] else {
            throw QueryStatementError(
                message: String(
                    localized: "queryStatement.mustBeDocument", defaultValue: "The \(what) must be a document { … }."),
                offset: call.offset)
        }
        return document
    }

    private static func number(_ values: [BSONValue], call: Call) throws(QueryStatementError) -> Int {
        let value: Int? =
            switch values.first {
            case .int32(let n)?: Int(n)
            case .int64(let n)?: Int(exactly: n)
            case .double(let n)? where n.rounded() == n && n >= 0 && n < 9e15: Int(n)
            default: nil
            }
        guard let value, value >= 0 else {
            throw QueryStatementError(
                message: String(
                    localized: "queryStatement.needsWholeNumber", defaultValue: "\(call.name)() needs a whole number."),
                offset: call.offset)
        }
        return value
    }

    private static func pipeline(_ text: String, offset: Int, parser: ShellParser) throws(QueryStatementError)
        -> [BSONDocument]
    {
        let values: [BSONValue]
        do throws(ShellParseError) {
            values = try parser.parseArray(text)
        } catch {
            throw QueryStatementError(
                message: String(
                    localized: "queryStatement.pipelineInvalid",
                    defaultValue: "The pipeline isn't valid: \(error.message)"),
                offset: error.offset)
        }
        return try pipelineStages(values, offset: offset)
    }

    private static func pipelineStages(_ values: [BSONValue], offset: Int) throws(QueryStatementError) -> [BSONDocument]
    {
        try values.map { (value) throws(QueryStatementError) -> BSONDocument in
            guard case .document(let stage) = value, stage.count == 1 else {
                throw QueryStatementError(
                    message: String(
                        localized: "queryStatement.stageMustBeDocument",
                        defaultValue: "Each pipeline stage must be one { $stage: … } document."), offset: offset)
            }
            return stage
        }
    }

    private static func substring(_ units: [UInt16], _ range: Range<Int>) -> String {
        String(decoding: units[range], as: UTF16.self)
    }

    /// The tokens' text run together, without the whitespace and comments between them.
    private static func joined(_ tokens: ArraySlice<ShellToken>, _ units: [UInt16]) -> String {
        tokens.map { substring(units, $0.range) }.joined()
    }

    private static func string(_ units: [UInt16], _ range: Range<Int>) -> String {
        guard range.lowerBound <= range.upperBound else { return "" }
        return String(decoding: units[range], as: UTF16.self)
    }
}
