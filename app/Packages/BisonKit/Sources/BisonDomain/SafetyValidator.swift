import BSONCore
import Foundation

/// One problem `SafetyValidator` found in an operation.
public struct SafetyFinding: Hashable, Sendable {
    public enum Severity: Hashable, Sendable {
        /// Allowed, but the caller must confirm first (the UI asks; `ConfirmationPolicy` escalates).
        case warn
        /// Refused. For MCP this is an `invalid_argument` tool error.
        case block
    }

    public enum Code: Hashable, Sendable {
        /// `$where`, `$function` or `$accumulator` (server-side JavaScript, MCP-30).
        case forbiddenOperator
        /// `$out` or `$merge` (AGG-03, MCP-31).
        case writeStage
        /// An update, delete or replace whose filter matches every document (MCP-25).
        case emptyFilterWrite
        /// More documents in one call than the tool allows.
        case tooManyDocuments
        /// Drops and renames, which agents never get (D5).
        case forbiddenForAgents
        /// A TTL index (`expireAfterSeconds`): the server will delete documents on its own.
        case expiringIndex
    }

    public var severity: Severity
    public var code: Code
    /// Where in the operation it was found, e.g. `pipeline[0].$facet.a[0].$lookup.pipeline[0].$match.$where`.
    public var path: String?
    /// The namespace involved, when known (the target of a write stage).
    public var namespace: MongoNamespace?
    public var message: String

    public init(
        severity: Severity, code: Code, path: String? = nil, namespace: MongoNamespace? = nil, message: String
    ) {
        self.severity = severity
        self.code = code
        self.path = path
        self.namespace = namespace
        self.message = message
    }
}

/// A namespace a pipeline reads from or writes to (for database allowlists, MCP-02).
public struct NamespaceReference: Hashable, Sendable {
    public enum Access: Hashable, Sendable { case read, write }

    /// Nil when the target can't be determined statically (a malformed stage); treat it as "unknown"
    /// and refuse it under an allowlist.
    public var namespace: MongoNamespace?
    public var access: Access
    /// The stage that references it: `$lookup`, `$graphLookup`, `$unionWith`, `$out` or `$merge`.
    public var stage: String
    public var path: String

    public init(namespace: MongoNamespace?, access: Access, stage: String, path: String) {
        self.namespace = namespace
        self.access = access
        self.stage = stage
        self.path = path
    }
}

/// Recursive safety checks over filters, updates and pipelines. Pure and shared by the UI and MCP.
///
/// Policy choices, per actor:
/// - **Forbidden operators** (`$where`, `$function`, `$accumulator`) are blocked for agents only (MCP-30).
///   A user may run server-side JavaScript against their own database, so for `.user` nothing is reported.
/// - **Write stages** are blocked for everyone unless the operation sets `writeStagesAllowed` (preview and the
///   agent `aggregate` tool never run them). With the flag they're a warning, which forces a confirmation.
/// - **Empty-filter writes** are blocked for agents (MCP-25) and a warning for users (the UI confirms).
/// - **Drops/renames** and **more than `agentInsertLimit` documents per insert** are blocked for agents.
///
/// Inserted and replacement documents are data, not queries, so they aren't scanned for operators.
public enum SafetyValidator {
    public static let forbiddenOperators: Set<String> = ["$where", "$function", "$accumulator"]
    /// `insert_documents` accepts at most this many documents per call (SPEC §6.3).
    public static let agentInsertLimit = 100

    public static func validate(_ operation: DatabaseOperation, actor: OperationActor) -> [SafetyFinding] {
        var findings: [SafetyFinding] = []
        let isAgent = actor.isAgent

        if isAgent {
            for (path, key) in forbiddenOperatorPaths(in: operation) {
                findings.append(
                    SafetyFinding(
                        severity: .block, code: .forbiddenOperator, path: path,
                        // Agent-facing text stays English with plain numbers (MCP output and the audit log).
                        message: "\(key) runs JavaScript on the server and isn't allowed for agents."
                    ))
            }
        }

        switch operation {
        case .aggregate(_, let pipeline, let writeStagesAllowed):
            for stage in writeStages(in: pipeline, database: operation.database) {
                let target = stage.namespace.map { " → \($0)" } ?? ""
                findings.append(
                    SafetyFinding(
                        severity: writeStagesAllowed ? .warn : .block, code: .writeStage, path: stage.path,
                        namespace: stage.namespace,
                        message: isAgent
                            ? "\(stage.stage)\(target) writes to a collection and can't run here."
                            : writeStagesAllowed
                                ? (stage.stage == "$out"
                                    // $out isn't an append: whatever the target held is gone, the source included.
                                    ? String(
                                        localized: "safetyValidator.outReplacesTheCollection",
                                        defaultValue:
                                            "\(stage.stage)\(target) replaces everything in that collection with the pipeline’s results."
                                    )
                                    : String(
                                        localized: "safetyValidator.writesToACollection",
                                        defaultValue: "\(stage.stage)\(target) writes to a collection."))
                                : String(
                                    localized: "safetyValidator.writesToACollectionAnd",
                                    defaultValue: "\(stage.stage)\(target) writes to a collection and can't run here.")
                    ))
            }
        case .update(_, let filter, _, _, _), .delete(_, let filter, _), .replace(_, let filter, _, _):
            if matchesEverything(filter) {
                findings.append(
                    SafetyFinding(
                        severity: isAgent ? .block : .warn, code: .emptyFilterWrite, path: "filter",
                        message: isAgent
                            ? "The filter matches every document in the collection."
                            : String(
                                localized: "safetyValidator.theFilterMatchesEvery",
                                defaultValue: "The filter matches every document in the collection.")
                    ))
            }
        case .insert(_, let documents) where isAgent && documents.count > agentInsertLimit:
            findings.append(
                SafetyFinding(
                    severity: .block, code: .tooManyDocuments, path: "documents",
                    message:
                        "Agents can insert at most \(agentInsertLimit) documents per call (got \(documents.count))."
                ))
        case .createIndex(_, _, let options?) where options["expireAfterSeconds"] != nil:
            findings.append(
                SafetyFinding(
                    severity: .warn, code: .expiringIndex, path: "options.expireAfterSeconds",
                    message: String(
                        localized: "safetyValidator.ttlIndex",
                        defaultValue: "This is a TTL index: the server will delete documents as they expire.")))
        default:
            break
        }

        if isAgent && operation.isDropOrRename {
            findings.append(
                SafetyFinding(
                    severity: .block, code: .forbiddenForAgents, namespace: operation.namespace,
                    message: "Agents can't drop or rename databases, collections or indexes."
                ))
        }
        return findings
    }

    // MARK: - Forbidden operators

    /// Every `$where` / `$function` / `$accumulator` key in the operation's queries, updates and pipelines,
    /// at any depth (sub-documents, arrays, `$expr`, `$facet`, `$lookup` / `$unionWith` sub-pipelines, …).
    public static func forbiddenOperatorPaths(in operation: DatabaseOperation) -> [(path: String, key: String)] {
        var parts: [(String, BSONValue)] = []
        switch operation {
        case .find(_, let filter, let projection, let sort):
            parts = [("filter", .document(filter))]
            if let projection { parts.append(("projection", .document(projection))) }
            if let sort { parts.append(("sort", .document(sort))) }
        case .aggregate(_, let pipeline, _):
            parts = [("pipeline", .array(BSONDocument(array: pipeline.map { .document($0) })))]
        case .count(_, let filter), .distinct(_, _, let filter), .delete(_, let filter, _),
            .replace(_, let filter, _, _):
            parts = [("filter", .document(filter))]
        case .update(_, let filter, let update, _, _):
            parts = [("filter", .document(filter))]
            switch update {
            case .document(let doc): parts.append(("update", .document(doc)))
            case .pipeline(let stages):
                parts.append(("update", .array(BSONDocument(array: stages.map { .document($0) }))))
            }
        case .createIndex(_, _, let options):
            if let options { parts = [("options", .document(options))] }
        case .insert, .dropIndex, .setIndexHidden, .dropCollection, .dropDatabase, .renameCollection:
            break
        }
        var found: [(path: String, key: String)] = []
        for (path, value) in parts { collectForbidden(value, path: path, into: &found) }
        return found
    }

    /// Forbidden-operator paths in any single value (a filter, an update or a pipeline as an array).
    public static func forbiddenOperatorPaths(in value: BSONValue, path: String = "") -> [(path: String, key: String)] {
        var found: [(path: String, key: String)] = []
        collectForbidden(value, path: path, into: &found)
        return found
    }

    private static func collectForbidden(
        _ value: BSONValue, path: String, into found: inout [(path: String, key: String)]
    ) {
        switch value {
        case .document(let doc):
            for element in doc {
                let child = join(path, element.key)
                if forbiddenOperators.contains(element.key) { found.append((child, element.key)) }
                collectForbidden(element.value, path: child, into: &found)
            }
        case .array(let doc):
            for (index, element) in doc.enumerated() {
                collectForbidden(element.value, path: "\(path)[\(index)]", into: &found)
            }
        default:
            break
        }
    }

    // MARK: - Pipelines

    /// Every `$out` / `$merge` in a pipeline, including inside `$facet`, `$lookup.pipeline` and
    /// `$unionWith.pipeline`. `namespace` is the target when it can be determined.
    public static func writeStages(in pipeline: [BSONDocument], database: String) -> [NamespaceReference] {
        referencedNamespaces(pipeline, database: database).filter { $0.access == .write }
    }

    /// Every namespace a pipeline reads or writes, recursively: `$lookup.from`, `$graphLookup.from`,
    /// `$unionWith` (string or `{ coll, pipeline }`), `$out` and `$merge`. The pipeline's own source
    /// collection isn't included. `database` resolves targets that don't name one.
    public static func referencedNamespaces(_ pipeline: [BSONDocument], database: String) -> [NamespaceReference] {
        var references: [NamespaceReference] = []
        walk(pipeline: pipeline.map { .document($0) }, path: "pipeline", database: database, into: &references)
        return references
    }

    private static func walk(
        pipeline stages: [BSONValue], path: String, database: String, into refs: inout [NamespaceReference]
    ) {
        for (index, stageValue) in stages.enumerated() {
            guard case .document(let stage) = stageValue else { continue }
            for element in stage {
                let stagePath = "\(path)[\(index)].\(element.key)"
                visit(stage: element.key, value: element.value, path: stagePath, database: database, into: &refs)
            }
        }
    }

    private static func visit(
        stage name: String, value: BSONValue, path: String, database: String, into refs: inout [NamespaceReference]
    ) {
        switch name {
        case "$out":
            refs.append(.init(namespace: target(value, database: database), access: .write, stage: name, path: path))
        case "$merge":
            let into: BSONValue? =
                if case .document(let spec) = value { spec["into"] } else { value }
            refs.append(
                .init(
                    namespace: into.flatMap { target($0, database: database) }, access: .write, stage: name, path: path)
            )
        case "$lookup", "$graphLookup":
            guard case .document(let spec) = value else { return }
            if let from = spec["from"] {
                refs.append(.init(namespace: target(from, database: database), access: .read, stage: name, path: path))
            }
            if case .array(let sub)? = spec["pipeline"] {
                walk(pipeline: sub.values, path: path + ".pipeline", database: database, into: &refs)
            }
        case "$unionWith":
            switch value {
            case .string:
                refs.append(.init(namespace: target(value, database: database), access: .read, stage: name, path: path))
            case .document(let spec):
                if let coll = spec["coll"] {
                    refs.append(
                        .init(namespace: target(coll, database: database), access: .read, stage: name, path: path))
                }
                if case .array(let sub)? = spec["pipeline"] {
                    walk(pipeline: sub.values, path: path + ".pipeline", database: database, into: &refs)
                }
            default:
                refs.append(.init(namespace: nil, access: .read, stage: name, path: path))
            }
        case "$facet":
            guard case .document(let facets) = value else { return }
            for facet in facets {
                if case .array(let sub) = facet.value {
                    walk(pipeline: sub.values, path: join(path, facet.key), database: database, into: &refs)
                }
            }
        default:
            break
        }
    }

    /// `"coll"` or `{ db, coll }`; nil for anything else.
    private static func target(_ value: BSONValue, database: String) -> MongoNamespace? {
        switch value {
        case .string(let coll):
            return MongoNamespace(database: database, collection: coll)
        case .document(let spec):
            guard case .string(let coll)? = spec["coll"] else { return nil }
            if case .string(let db)? = spec["db"] { return MongoNamespace(database: db, collection: coll) }
            return MongoNamespace(database: database, collection: coll)
        default:
            return nil
        }
    }

    // MARK: - Empty filters

    /// Whether a filter matches every document (MCP-25): `{}`, `{ $alwaysTrue: 1 }`, `{ $sampleRate: 1 }`,
    /// `{ $expr: <always true> }` (a truthy constant, an array or object literal, `"$$ROOT"`, `$toBool` or `$literal`
    /// of a truthy constant, or operators over constants such as `{ $eq: [1, 1] }`), conditions every `_id` meets
    /// (`$exists` with anything the server reads as true, `$ne: null`, `$gt`/`$gte` MinKey, `$lt`/`$lte` MaxKey), any
    /// field `$nin: []`, `$not` of a condition nothing meets, and `$and`, `$or` and `$nor` of these (a `$nor` whose
    /// every clause matches nothing, such as `{ _id: { $exists: false } }`, `$alwaysFalse` or a falsy `$expr`).
    /// `$comment` is ignored. Conservative: anything it doesn't recognize counts as a real filter.
    public static func matchesEverything(_ filter: BSONDocument) -> Bool {
        ConstantFilter.match(filter) == true
    }

    private static func join(_ path: String, _ key: String) -> String {
        path.isEmpty ? key : "\(path).\(key)"
    }
}

/// Query filters whose outcome doesn't depend on the document, for `matchesEverything`. Three-valued, so `$nor` and
/// `$not` can turn "matches nothing" into "matches everything": true when every document matches, false when none
/// does, nil when it depends on the document or isn't understood. `_id: { $ne: null }` and the MinKey and MaxKey
/// bounds leave out at most the one document whose `_id` is that value, so they count as matching everything. A
/// filter the server refuses runs nothing, so deciding one either way can only refuse a broken filter.
enum ConstantFilter {
    static func match(_ filter: BSONDocument) -> Bool? {
        match(filter, depth: 0)
    }

    /// Nesting followed before giving up; deeper filters count as real ones.
    private static let maxDepth = 32

    /// A filter document's clauses all apply (an implicit `$and`).
    private static func match(_ filter: BSONDocument, depth: Int) -> Bool? {
        guard depth < maxDepth else { return nil }
        return all(filter.map { clause($0.key, $0.value, depth: depth) })
    }

    private static func clause(_ key: String, _ value: BSONValue, depth: Int) -> Bool? {
        switch (key, value) {
        case ("$comment", _): return true
        // The server takes only 1 for these, and refuses anything else.
        case ("$alwaysTrue", _): return true
        case ("$alwaysFalse", _): return false
        case ("$sampleRate", let rate): return sampleRate(rate)
        case ("$expr", let expression): return ConstantExpression.truth(of: expression)
        case ("$and", .array(let clauses)):
            return subfilters(clauses, depth: depth).flatMap { all($0) }
        case ("$or", .array(let clauses)):
            return subfilters(clauses, depth: depth).flatMap { $0.isEmpty ? true : any($0) }
        case ("$nor", .array(let clauses)):
            return subfilters(clauses, depth: depth).flatMap { $0.isEmpty ? true : any($0).map(!) }
        // A schema without keywords accepts every document.
        case ("$jsonSchema", .document(let schema)) where schema.isEmpty: return true
        case (let field, .document(let condition)) where !field.hasPrefix("$"):
            return fieldCondition(field, condition, depth: depth + 1)
        default: return nil
        }
    }

    /// Each clause of `$and`, `$or` or `$nor` decided; nil when one isn't a filter document (the server refuses it).
    private static func subfilters(_ clauses: BSONDocument, depth: Int) -> [Bool?]? {
        var decided: [Bool?] = []
        for clause in clauses {
            guard case .document(let filter) = clause.value else { return nil }
            decided.append(match(filter, depth: depth + 1))
        }
        return decided
    }

    /// `{ field: { $op: …, … } }`: every operator applies. A document without operators is an equality with it.
    private static func fieldCondition(_ field: String, _ condition: BSONDocument, depth: Int) -> Bool? {
        guard depth < maxDepth, !condition.isEmpty, condition.allSatisfy({ $0.key.hasPrefix("$") }) else { return nil }
        return all(condition.map { fieldOperator(field, $0.key, $0.value, depth: depth) })
    }

    private static func fieldOperator(_ field: String, _ name: String, _ operand: BSONValue, depth: Int) -> Bool? {
        switch (name, operand) {
        // Nothing is in an empty list; every value is outside it, a missing field's too.
        case ("$in", .array(let list)) where list.isEmpty: return false
        case ("$nin", .array(let list)) where list.isEmpty: return true
        case ("$not", .document(let inner)): return fieldCondition(field, inner, depth: depth + 1).map(!)
        default: break
        }
        // Every document has an `_id`; MinKey sorts below every value and MaxKey above.
        guard field == "_id" else { return nil }
        switch (name, operand) {
        // The server reads `$exists`'s operand as true unless it's false, a numeric zero, null or undefined.
        case ("$exists", let flag): return ConstantExpression.truthiness(of: flag)
        case ("$ne", .null): return true
        case ("$gt", .minKey), ("$gte", .minKey), ("$lt", .maxKey), ("$lte", .maxKey): return true
        case ("$gt", .maxKey), ("$lt", .minKey): return false
        default: return nil
        }
    }

    /// `$sampleRate` keeps each document with that probability: 1 keeps all of them, 0 none.
    private static func sampleRate(_ rate: BSONValue) -> Bool? {
        let value: Double? =
            switch rate {
            case .int32(let number): Double(number)
            case .int64(let number): Double(number)
            case .double(let number): number
            case .decimal128(let number): Double(number.description)
            default: nil
            }
        guard let value, !value.isNaN else { return nil }
        if value >= 1 { return true }
        return value == 0 ? false : nil
    }

    /// All of `clauses` hold: false when one never does, true when every one always does, nil otherwise.
    private static func all(_ clauses: [Bool?]) -> Bool? {
        if clauses.contains(false) { return false }
        return clauses.allSatisfy { $0 == true } ? true : nil
    }

    /// At least one of `clauses` holds: true when one always does, false when none ever does, nil otherwise.
    private static func any(_ clauses: [Bool?]) -> Bool? {
        if clauses.contains(true) { return true }
        return clauses.allSatisfy { $0 == false } ? false : nil
    }
}

/// Aggregation expressions whose truth doesn't depend on the document, for `matchesEverything`: constants, and the
/// comparison and logical operators over them. A field path (`"$a"`) or variable (`"$$NOW"`) is never a constant
/// value, except that comparing an expression with itself is decided (`{ $eq: ["$a", "$a"] }` is true for every
/// document); some are truthy whatever they hold (`"$$ROOT"`, `"$$NOW"`, `{ $type: … }`).
enum ConstantExpression {
    /// True or false when `expression` is the same for every document; nil when it depends on the document or isn't
    /// understood (callers then treat the filter as a real one).
    static func truth(of expression: BSONValue) -> Bool? {
        truth(of: expression, depth: 0)
    }

    /// Nesting followed before giving up; deeper expressions count as real filters.
    private static let maxDepth = 32

    private static func truth(of expression: BSONValue, depth: Int) -> Bool? {
        guard depth < maxDepth else { return nil }
        if let value = value(of: expression, depth: depth) { return truthiness(of: value) }
        switch expression {
        // An array, or an object of plain keys, evaluates to an array or an object whatever its elements hold, and
        // both are truthy: `{ $expr: ["$a"] }` matches every document.
        case .array: return true
        case .document(let document) where !document.contains(where: { $0.key.hasPrefix("$") }): return true
        // The document itself is an object, and the time a date: `{ $expr: "$$ROOT" }` matches every document too.
        case .string(let name) where ["$$ROOT", "$$CURRENT", "$$NOW"].contains(name): return true
        default: break
        }
        guard case .document(let document) = expression, let element = soleElement(document) else {
            return nil
        }
        let operands = arguments(element.value)
        switch element.key {
        case "$and":
            let truths = operands.map { truth(of: $0, depth: depth + 1) }
            if truths.contains(false) { return false }
            return truths.allSatisfy { $0 == true } ? true : nil
        case "$or":
            let truths = operands.map { truth(of: $0, depth: depth + 1) }
            if truths.contains(true) { return true }
            return truths.allSatisfy { $0 == false } ? false : nil
        case "$not":
            guard operands.count == 1, let inner = truth(of: operands[0], depth: depth + 1) else { return nil }
            return !inner
        case "$eq", "$ne", "$gt", "$gte", "$lt", "$lte":
            return comparison(element.key, operands, depth: depth)
        case "$type":
            // Always a type's name ("missing" for a missing field): a non-empty string, so truthy.
            return true
        case "$toBool":
            // Converts its operand by its truthiness (any string, "false" too, is true). An array or an object can't
            // be converted and fails the query, so calling those true only refuses a filter that runs nothing.
            guard operands.count == 1 else { return nil }
            return truth(of: operands[0], depth: depth + 1)
        default:
            return nil
        }
    }

    /// `operator`'s two operands compared: by value when both are constant, or as the same expression twice.
    private static func comparison(_ name: String, _ operands: [BSONValue], depth: Int) -> Bool? {
        guard operands.count == 2 else { return nil }
        if let left = value(of: operands[0], depth: depth + 1), let right = value(of: operands[1], depth: depth + 1),
            let order = compare(left, right)
        {
            switch name {
            case "$eq": return order == .orderedSame
            case "$ne": return order != .orderedSame
            case "$gt": return order == .orderedDescending
            case "$gte": return order != .orderedAscending
            case "$lt": return order == .orderedAscending
            default: return order != .orderedDescending
            }
        }
        // The same deterministic expression on both sides is equal to itself for every document (a missing field
        // equals a missing field). `$rand` is the one expression that differs between evaluations.
        guard operands[0] == operands[1], !mentionsRandom(operands[0]) else { return nil }
        return ["$eq", "$gte", "$lte"].contains(name)
    }

    /// The value of a constant expression, or nil when it depends on the document. (`BSONValue` is nil-literal
    /// expressible, so every "not constant" below is a plain `return nil`, never a `nil` that could become `.null`.)
    private static func value(of expression: BSONValue, depth: Int) -> BSONValue? {
        guard depth < maxDepth else { return nil }
        switch expression {
        case .string(let text):
            guard !text.hasPrefix("$") else { return nil }
            return expression
        case .array(let elements):
            guard elements.allSatisfy({ value(of: $0.value, depth: depth + 1) != nil }) else { return nil }
            return expression
        case .document(let document):
            if let element = soleElement(document), element.key == "$literal" { return element.value }
            // A document of plain keys is an object literal; one `$`-key is an operator (decided by `truth`).
            guard document.allSatisfy({ !$0.key.hasPrefix("$") && value(of: $0.value, depth: depth + 1) != nil })
            else { return nil }
            return expression
        default:
            return expression
        }
    }

    /// The only element of a one-key document (an operator and its argument).
    private static func soleElement(_ document: BSONDocument) -> BSONDocument.Element? {
        guard document.count == 1 else { return nil }
        var elements = document.makeIterator()
        return elements.next()
    }

    /// An operator's arguments: an array's elements, or the one value given without an array.
    private static func arguments(_ value: BSONValue) -> [BSONValue] {
        if case .array(let elements) = value { return elements.values }
        return [value]
    }

    /// The server's truthiness, in aggregation and for `$exists`'s operand alike: false, null, undefined and numeric
    /// zero (NaN isn't zero) are false; everything else is true.
    static func truthiness(of value: BSONValue) -> Bool {
        switch value {
        case .bool(let bool): bool
        case .null, .undefined: false
        case .int32(let number): number != 0
        case .int64(let number): number != 0
        case .double(let number): number != 0
        // A zero's canonical text has no digit but 0 before its exponent ("0", "-0.00", "0E+3"); NaN and the
        // infinities aren't zero.
        case .decimal128(let number):
            number.isNaN || number.isInfinite
                || number.description.prefix { $0 != "E" }.contains { "123456789".contains($0) }
        default: true
        }
    }

    /// Orders two constants the way the server would, for the types it's sure about; nil otherwise.
    private static func compare(_ left: BSONValue, _ right: BSONValue) -> ComparisonResult? {
        // Equal by BSON type and encoding, as the server compares (NaN equals NaN there too).
        if left == right { return .orderedSame }
        switch (left, right) {
        case (.string(let a), .string(let b)):
            // Byte order, as MongoDB compares strings without a collation.
            let (x, y) = (Array(a.utf8), Array(b.utf8))
            return x == y ? .orderedSame : x.lexicographicallyPrecedes(y) ? .orderedAscending : .orderedDescending
        case (.bool(let a), .bool(let b)):
            return a == b ? .orderedSame : (a ? .orderedDescending : .orderedAscending)
        case (.null, .null):
            return .orderedSame
        default:
            guard let a = integer(left), let b = integer(right) else {
                guard let a = double(left), let b = double(right), !a.isNaN, !b.isNaN else { return nil }
                return a == b ? .orderedSame : a < b ? .orderedAscending : .orderedDescending
            }
            return a == b ? .orderedSame : a < b ? .orderedAscending : .orderedDescending
        }
    }

    private static func integer(_ value: BSONValue) -> Int64? {
        switch value {
        case .int32(let number): Int64(number)
        case .int64(let number): number
        default: nil
        }
    }

    private static func double(_ value: BSONValue) -> Double? {
        switch value {
        case .int32(let number): Double(number)
        case .int64(let number): Double(exactly: number)
        case .double(let number): number
        default: nil
        }
    }

    private static func mentionsRandom(_ value: BSONValue) -> Bool {
        switch value {
        case .document(let document), .array(let document):
            document.contains { $0.key == "$rand" || mentionsRandom($0.value) }
        default:
            false
        }
    }
}
