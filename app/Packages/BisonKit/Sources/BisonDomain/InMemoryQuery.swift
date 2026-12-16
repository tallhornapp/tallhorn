import BSONCore
import Foundation

/// The query subset the in-memory connector supports (demo mode and tests only): equality and comparison
/// operators (`$eq $ne $gt $gte $lt $lte $in $nin $exists $type`), `$and`/`$or`/`$nor`, `$expr` (the expressions
/// `InMemoryExpression` evaluates), dotted paths, a single-key sort, inclusion projections, and a collation's
/// strength. The live driver sends real queries to MongoDB.
enum InMemoryQuery {
    static func matches(_ document: BSONDocument, filter: BSONDocument, collation: InMemoryCollation? = nil) -> Bool {
        filter.allSatisfy { element in
            switch element.key {
            case "$and":
                return clauses(element.value).allSatisfy { matches(document, filter: $0, collation: collation) }
            case "$or": return clauses(element.value).contains { matches(document, filter: $0, collation: collation) }
            case "$nor":
                return !clauses(element.value).contains { matches(document, filter: $0, collation: collation) }
            case "$expr": return InMemoryExpression.evaluate(element.value, in: document) == .bool(true)
            default: return matches(document[path: element.key], condition: element.value, collation: collation)
            }
        }
    }

    private static func clauses(_ value: BSONValue) -> [BSONDocument] {
        guard case .array(let array) = value else { return [] }
        return array.values.compactMap { if case .document(let d) = $0 { d } else { nil } }
    }

    /// `{field: value}` or `{field: {$op: value, …}}`.
    private static func matches(_ value: BSONValue?, condition: BSONValue, collation: InMemoryCollation?) -> Bool {
        func equal(_ candidate: BSONValue) -> Bool {
            if let collation, case .string(let lhs)? = value, case .string(let rhs) = candidate {
                return collation.compare(lhs, rhs) == 0
            }
            return value == candidate
        }
        guard case .document(let operators) = condition, operators.keys.first?.hasPrefix("$") == true else {
            return equal(condition)
        }
        return operators.allSatisfy { op in
            switch op.key {
            case "$eq": return equal(op.value)
            case "$ne": return !equal(op.value)
            case "$gt": return value != nil && compare(value, op.value, collation: collation) > 0
            case "$gte": return value != nil && compare(value, op.value, collation: collation) >= 0
            case "$lt": return value != nil && compare(value, op.value, collation: collation) < 0
            case "$lte": return value != nil && compare(value, op.value, collation: collation) <= 0
            case "$in": return clauseValues(op.value).contains(where: equal)
            case "$nin": return !clauseValues(op.value).contains(where: equal)
            case "$exists": return (value != nil) == (op.value != .bool(false) && op.value != .int32(0))
            case "$type": return value.map { .string($0.typeName) } == op.value
            default: return false
            }
        }
    }

    private static func clauseValues(_ value: BSONValue) -> [BSONValue] {
        if case .array(let array) = value { return array.values }
        return []
    }

    /// Runs the pipeline stages the demo engine understands: `$match`, `$sort`, `$skip`, `$limit`, `$project`
    /// (inclusion), `$count`, `$set`/`$addFields` (constants), `$unset`, `$unwind` and `$group` (the accumulators and
    /// expressions in `InMemoryExpression`, enough for dashboard charts). Unknown stages pass documents through.
    static func run(_ pipeline: [BSONDocument], on input: [BSONDocument]) -> [BSONDocument] {
        var documents = input
        for stage in pipeline {
            guard let first = stage.first(where: { _ in true }) else { continue }
            switch (first.key, first.value) {
            case ("$match", .document(let filter)): documents = documents.filter { matches($0, filter: filter) }
            case ("$sort", .document(let sort)): documents = sorted(documents, by: sort)
            case ("$skip", let value): documents = Array(documents.dropFirst(Int(number(value) ?? 0)))
            case ("$limit", let value): documents = Array(documents.prefix(Int(number(value) ?? 0)))
            case ("$project", .document(let projection)): documents = documents.map { project($0, projection) }
            case ("$count", .string(let field)):
                documents = [(try? BSONDocument([(field, .int32(Int32(documents.count)))])) ?? [:]]
            case ("$set", .document(let fields)), ("$addFields", .document(let fields)):
                let change = DocumentUpdate(set: fields.map { ($0.key, $0.value) }, unset: [])
                documents = documents.map { DocumentDiff.apply(change, to: $0) }
            case ("$unset", let value):
                let paths: [String] =
                    switch value {
                    case .string(let path): [path]
                    case .array(let list): list.values.compactMap { if case .string(let p) = $0 { p } else { nil } }
                    default: []
                    }
                documents = documents.map { DocumentDiff.apply(DocumentUpdate(set: [], unset: paths), to: $0) }
            case ("$unwind", let spec): documents = InMemoryExpression.unwind(documents, spec)
            case ("$group", .document(let spec)): documents = InMemoryExpression.group(documents, spec)
            default: continue
            }
        }
        return documents
    }

    /// `{$set: {…}, $unset: {…}}` as a `DocumentUpdate` (the operators the in-memory engine supports).
    static func update(from document: BSONDocument) -> DocumentUpdate {
        var set: [(path: String, value: BSONValue)] = []
        var unset: [String] = []
        if case .document(let fields) = document["$set"] { set = fields.map { ($0.key, $0.value) } }
        if case .document(let fields) = document["$unset"] { unset = fields.map(\.key) }
        return DocumentUpdate(set: set, unset: unset)
    }

    static func sorted(
        _ documents: [BSONDocument], by sort: BSONDocument, collation: InMemoryCollation? = nil
    ) -> [BSONDocument] {
        let keys = sort.map { ($0.key, $0.value == .int32(-1) || $0.value == .int64(-1) || $0.value == .double(-1)) }
        guard !keys.isEmpty else { return documents }
        return documents.enumerated().sorted { a, b in
            for (key, descending) in keys {
                let order = compare(a.element[path: key], b.element[path: key], collation: collation)
                if order != 0 { return descending ? order > 0 : order < 0 }
            }
            return a.offset < b.offset  // stable, like the server's sort on ties in practice
        }.map(\.element)
    }

    /// Inclusion projections, plus computed fields (`{ name: "$_id.c" }`) as the aggregation `$project` allows.
    static func project(_ document: BSONDocument, _ projection: BSONDocument?) -> BSONDocument {
        guard let projection, !projection.isEmpty else { return document }
        func included(_ value: BSONValue) -> Bool? {
            switch value {
            case .int32(let flag): flag != 0
            case .int64(let flag): flag != 0
            case .double(let flag): flag != 0
            case .bool(let flag): flag
            default: nil
            }
        }
        var fields: [(String, BSONValue)] = []
        if let spec = projection["_id"], included(spec) == nil {
            // A computed `_id` (`{ _id: "$ref" }`), as the server's find projection allows.
            if let value = InMemoryExpression.evaluate(spec, in: document) { fields.append(("_id", value)) }
        } else if projection["_id"].flatMap(included) ?? true, let id = document["_id"] {
            fields.append(("_id", id))
        }
        for element in projection where element.key != "_id" {
            if let include = included(element.value) {
                if include, let value = document[path: element.key] { fields.append((element.key, value)) }
            } else if let value = InMemoryExpression.evaluate(element.value, in: document) {
                fields.append((element.key, value))
            }
        }
        return (try? BSONDocument(fields)) ?? document
    }

    /// Missing < numbers < strings < everything else (by type name); good enough for sample data.
    static func compare(_ lhs: BSONValue?, _ rhs: BSONValue?, collation: InMemoryCollation? = nil) -> Int {
        switch (lhs, rhs) {
        case (nil, nil): return 0
        case (nil, _): return -1
        case (_, nil): return 1
        case (let l?, let r?):
            if let a = number(l), let b = number(r) { return a < b ? -1 : a > b ? 1 : 0 }
            if case .string(let a) = l, case .string(let b) = r {
                if let collation { return collation.compare(a, b) }
                return a < b ? -1 : a > b ? 1 : 0
            }
            if case .date(let a) = l, case .date(let b) = r { return a < b ? -1 : a > b ? 1 : 0 }
            if case .objectId(let a) = l, case .objectId(let b) = r {
                return a.bytes.lexicographicallyPrecedes(b.bytes) ? -1 : a == b ? 0 : 1
            }
            return l.typeName < r.typeName ? -1 : l.typeName > r.typeName ? 1 : 0
        }
    }

    static func number(_ value: BSONValue) -> Double? {
        switch value {
        case .int32(let i): Double(i)
        case .int64(let i): Double(i)
        case .double(let d): d
        case .decimal128(let d): Double(d.description)
        default: nil
        }
    }
}

/// The part of a collation the demo engine honours, its strength: 1 compares base letters only (ignoring case and
/// accents), 2 ignores case. Strength 3 (the default) and the "simple" locale compare exactly, as without one.
struct InMemoryCollation {
    let options: String.CompareOptions
    let locale: Locale

    init?(_ collation: BSONDocument?) {
        guard let collation, case .string(let identifier)? = collation["locale"], identifier != "simple" else {
            return nil
        }
        switch collation["strength"].flatMap(InMemoryQuery.number) ?? 3 {
        case ...1: options = [.caseInsensitive, .diacriticInsensitive]
        case ...2: options = .caseInsensitive
        default: return nil
        }
        locale = Locale(identifier: identifier)
    }

    func compare(_ lhs: String, _ rhs: String) -> Int {
        switch lhs.compare(rhs, options: options, range: nil, locale: locale) {
        case .orderedAscending: -1
        case .orderedSame: 0
        case .orderedDescending: 1
        }
    }
}
