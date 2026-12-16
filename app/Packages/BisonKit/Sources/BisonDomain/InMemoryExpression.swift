import BSONCore
import Foundation
import SuiteCore

/// The aggregation expressions, accumulators and `$unwind`/`$group` stages the in-memory engine evaluates (demo
/// mode and tests only; the live driver sends pipelines to MongoDB). Covers what dashboard charts generate:
/// field paths, literals, `$dateTrunc`, `$dateFromParts`, date parts, `$toInt`, numeric bins, `$size`, `$arrayElemAt`, `$ifNull`, `$cond` on
/// equality or on a type check (`$isNumber`, `$isArray`, `$type` with `$in`), and the
/// `$sum $avg $min $max $count $first $last $addToSet $push` accumulators. Dates are UTC.
enum InMemoryExpression {
    static func unwind(_ documents: [BSONDocument], _ spec: BSONValue) -> [BSONDocument] {
        var path: String?
        var preserve = false
        switch spec {
        case .string(let value): path = value
        case .document(let options):
            if case .string(let value)? = options["path"] { path = value }
            preserve = options["preserveNullAndEmptyArrays"] == .bool(true)
        default: break
        }
        guard let path, path.hasPrefix("$") else { return documents }
        let field = String(path.dropFirst())
        return documents.flatMap { document -> [BSONDocument] in
            switch document[path: field] {
            case .array(let array)? where !array.isEmpty:
                return array.values.map { set(field, $0, in: document) }
            case .array?, nil, .null?:
                return preserve ? [document] : []
            case let value?:
                return [set(field, value, in: document)]
            }
        }
    }

    static func group(_ documents: [BSONDocument], _ spec: BSONDocument) -> [BSONDocument] {
        let key = spec["_id"] ?? .null
        var order: [BSONValue] = []
        var members: [BSONValue: [BSONDocument]] = [:]
        for document in documents {
            let value = evaluate(key, in: document) ?? .null
            if members[value] == nil { order.append(value) }
            members[value, default: []].append(document)
        }
        return order.map { id in
            let group = members[id] ?? []
            var fields: [(String, BSONValue)] = [("_id", id)]
            for element in spec where element.key != "_id" {
                guard case .document(let accumulator) = element.value, let op = accumulator.first(where: { _ in true })
                else { continue }
                fields.append((element.key, accumulate(op.key, op.value, over: group)))
            }
            return (try? BSONDocument(fields)) ?? BSONDocument()
        }
    }

    private static func accumulate(_ op: String, _ argument: BSONValue, over group: [BSONDocument]) -> BSONValue {
        let values = group.compactMap { evaluate(argument, in: $0) }.filter { $0 != .null }
        let numbers = values.compactMap(InMemoryQuery.number)
        switch op {
        case "$sum":
            if case .int32(let constant) = argument { return .int32(constant * Int32(group.count)) }
            let integers = values.allSatisfy {
                if case .int32 = $0 { true } else if case .int64 = $0 { true } else { false }
            }
            return integers ? .int64(Int64(numbers.reduce(0, +))) : .double(numbers.reduce(0, +))
        case "$count": return .int32(Int32(group.count))
        case "$avg": return numbers.isEmpty ? .null : .double(numbers.reduce(0, +) / Double(numbers.count))
        case "$min": return values.min { InMemoryQuery.compare($0, $1) < 0 } ?? .null
        case "$max": return values.max { InMemoryQuery.compare($0, $1) < 0 } ?? .null
        case "$first": return group.first.flatMap { evaluate(argument, in: $0) } ?? .null
        case "$last": return group.last.flatMap { evaluate(argument, in: $0) } ?? .null
        case "$push": return .array(BSONDocument(array: values))
        case "$addToSet":
            var seen = Set<BSONValue>()
            return .array(BSONDocument(array: values.filter { seen.insert($0).inserted }))
        default: return .null
        }
    }

    /// An aggregation expression's value for `document`; nil for a missing field.
    static func evaluate(_ expression: BSONValue, in document: BSONDocument) -> BSONValue? {
        switch expression {
        case .string(let text) where text.hasPrefix("$$"):
            return text == "$$ROOT" ? .document(document) : nil
        case .string(let text) where text.hasPrefix("$"):
            return document[path: String(text.dropFirst())]
        case .document(let object):
            guard let op = object.first(where: { _ in true }), op.key.hasPrefix("$"), object.count == 1 else {
                let fields = object.map { ($0.key, evaluate($0.value, in: document) ?? .null) }
                return .document((try? BSONDocument(fields)) ?? BSONDocument())
            }
            // A literal's content is data, never evaluated (it may look like expressions).
            if op.key == "$literal" { return op.value }
            return apply(op.key, op.value, in: document)
        default:
            return expression
        }
    }

    private static func arguments(_ value: BSONValue, in document: BSONDocument) -> [BSONValue?] {
        if case .array(let list) = value { return list.values.map { evaluate($0, in: document) } }
        return [evaluate(value, in: document)]
    }

    private static func apply(_ op: String, _ value: BSONValue, in document: BSONDocument) -> BSONValue? {
        let args = arguments(value, in: document)
        switch op {
        case "$ifNull": return args.first { $0 != nil && $0 != .null } ?? nil
        case "$size":
            if case .array(let array)? = args.first { return .int32(Int32(array.count)) }
            return nil
        case "$arrayElemAt":
            guard args.count == 2, case .array(let array)? = args[0], let index = args[1].flatMap(InMemoryQuery.number)
            else { return nil }
            let values = array.values
            let position = index < 0 ? values.count + Int(index) : Int(index)
            // `BSONValue` is nil-literal convertible (to .null), so spell out "missing".
            return values.indices.contains(position) ? values[position] : BSONValue?.none
        case "$floor":
            return args.first.flatMap { $0 }.flatMap(InMemoryQuery.number).map { .double(Foundation.floor($0)) }
        case "$divide", "$multiply", "$add", "$subtract":
            let numbers = args.compactMap { $0.flatMap(InMemoryQuery.number) }
            guard numbers.count == args.count, let first = numbers.first else { return nil }
            let rest = numbers.dropFirst()
            let result: Double =
                switch op {
                case "$divide": rest.first.map { $0 == 0 ? .nan : first / $0 } ?? first
                case "$multiply": rest.reduce(first, *)
                case "$add": rest.reduce(first, +)
                default: rest.reduce(first, -)
                }
            return result.isNaN ? nil : .double(result)
        case "$eq":
            return args.count == 2 ? .bool(args[0] == args[1]) : nil
        case "$and":
            return .bool(args.allSatisfy(isTruthy))
        case "$getField":
            switch args.first ?? nil {
            case .string(let name)?: return field(name, of: document)
            case .document(let spec)?:
                guard case .string(let name)? = spec["field"], case .document(let input)? = spec["input"] else {
                    return nil
                }
                return field(name, of: input)
            default: return nil
            }
        case "$setField", "$unsetField":
            guard case .document(let spec)? = args.first ?? nil, case .string(let name)? = spec["field"],
                case .document(let input)? = spec["input"]
            else { return nil }
            // `BSONValue` is nil-literal convertible (to .null), so spell out "removed".
            let value: BSONValue? = op == "$setField" ? spec["value"] ?? .null : BSONValue?.none
            let write = FieldWrite(name: name, value: value)
            return .document(DocumentDiff.applying([write], to: input))
        case "$mergeObjects":
            var merged = BSONDocument()
            for case .document(let next)? in args {
                merged = DocumentDiff.applying(next.map { FieldWrite(name: $0.key, value: $0.value) }, to: merged)
            }
            return .document(merged)
        case "$isNumber":
            return .bool((args.first ?? nil).flatMap(InMemoryQuery.number) != nil)
        case "$isArray":
            if case .array? = args.first ?? nil { return .bool(true) }
            return .bool(false)
        case "$type":
            return .string((args.first ?? nil)?.typeName ?? "missing")
        case "$in":
            guard args.count == 2, case .array(let list)? = args[1] else { return nil }
            return .bool(list.values.contains(args[0] ?? .null))
        case "$cond":
            guard args.count == 3 else { return nil }
            return args[0] == .bool(true) ? args[1] : args[2]
        case "$toInt":
            return args.first.flatMap { $0 }.flatMap(InMemoryQuery.number).map { .int32(Int32($0)) }
        case "$dateFromParts":
            guard case .document(let options) = value else { return nil }
            func part(_ key: String) -> Int? {
                options[key].flatMap { evaluate($0, in: document) }.flatMap(InMemoryQuery.number).map { Int($0) }
            }
            var components = DateComponents()
            if let isoYear = part("isoWeekYear") {
                components.yearForWeekOfYear = isoYear
                components.weekOfYear = part("isoWeek") ?? 1
                components.weekday = 2  // Monday
            } else {
                guard let year = part("year") else { return nil }
                components.year = year
                components.month = part("month") ?? 1
                components.day = part("day") ?? 1
                components.hour = part("hour") ?? 0
            }
            guard let date = calendar.date(from: components) else { return nil }
            return .date(Int64((date.timeIntervalSince1970 * 1_000).rounded()))
        case "$toString":
            return args.first.flatMap { $0 }.map { .string(DisplayFormatter.preview($0)) }
        case "$dateTrunc":
            guard case .document(let options) = value,
                let date = options["date"].flatMap({ evaluate($0, in: document) }),
                case .date(let milliseconds) = date, case .string(let unit)? = options["unit"]
            else { return nil }
            return truncate(milliseconds, unit: unit).map(BSONValue.date)
        case "$year", "$month", "$dayOfMonth", "$dayOfWeek", "$hour", "$isoWeek", "$week", "$isoWeekYear":
            let dateArgument: BSONValue? =
                if case .document(let options) = value, let date = options["date"] { evaluate(date, in: document) } else
                { args.first ?? nil }
            guard case .date(let milliseconds)? = dateArgument else { return nil }
            return part(op, of: milliseconds).map { .int32(Int32($0)) }
        default:
            return nil
        }
    }

    /// A top-level field of `document`, matched by its bytes like the server does; nil when missing.
    private static func field(_ name: String, of document: BSONDocument) -> BSONValue? {
        document.first { $0.key.utf8.elementsEqual(name.utf8) }?.value
    }

    /// Aggregation truthiness: false, null, undefined, missing and zero are false; everything else is true.
    private static func isTruthy(_ value: BSONValue?) -> Bool {
        switch value {
        case nil, .bool(false)?, .null?, .undefined?: false
        case let value?: InMemoryQuery.number(value).map { $0 != 0 } ?? true
        }
    }

    /// Runs an update pipeline of `$replaceWith`/`$replaceRoot` stages on one document, as the server does: each stage
    /// replaces the document with its expression's value, and `_id` can't change (a missing one is put back first).
    static func applyUpdatePipeline(_ pipeline: [BSONDocument], to document: BSONDocument) throws(Problem)
        -> BSONDocument
    {
        var current = document
        for stage in pipeline {
            let expression: BSONValue?
            switch (stage.keys.first, stage.values.first) {
            case ("$replaceWith"?, let value?): expression = value
            case ("$replaceRoot"?, .document(let spec)?): expression = spec["newRoot"]
            case ("$unset"?, let value?):
                // Top-level names only, which is all the editor sends.
                let names: [String] =
                    switch value {
                    case .string(let name): [name]
                    case .array(let list):
                        list.values.compactMap { if case .string(let name) = $0 { name } else { nil } }
                    default: []
                    }
                guard !names.isEmpty, names.allSatisfy(DocumentDiff.isExpressible) else {
                    throw WriteDocumentRules.invalidPipelineStage
                }
                current = DocumentUpdate.document(
                    current.filter { element in !names.contains { $0.utf8.elementsEqual(element.key.utf8) } }
                        .map { ($0.key, $0.value) })
                continue
            default: throw WriteDocumentRules.pipelineNeedsNewerServer(details: "The demo can't run this update.")
            }
            guard let expression, case .document(var next)? = evaluate(expression, in: current) else {
                throw WriteDocumentRules.invalidPipelineStage
            }
            if let id = document["_id"] {
                switch next["_id"] {
                case nil: next = DocumentUpdate.document([("_id", id)] + next.map { ($0.key, $0.value) })
                case id?: break
                default:
                    throw Problem(
                        title: String(
                            localized: "inMemoryExpression.theIdCantChange", defaultValue: "The _id field can't change"),
                        message: String(
                            localized: "inMemoryExpression.anUpdateCantChange",
                            defaultValue: "An update can't change a document's _id."))
                }
            }
            current = next
        }
        return current
    }

    private static var calendar: Calendar {
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        return calendar
    }

    private static func truncate(_ milliseconds: Int64, unit: String) -> Int64? {
        let date = Date(timeIntervalSince1970: Double(milliseconds) / 1_000)
        let calendar = calendar
        let components: Set<Calendar.Component>
        switch unit {
        case "year": components = [.year]
        case "quarter", "month": components = [.year, .month]
        case "week": components = [.yearForWeekOfYear, .weekOfYear]
        case "day": components = [.year, .month, .day]
        case "hour": components = [.year, .month, .day, .hour]
        case "minute": components = [.year, .month, .day, .hour, .minute]
        default: return nil
        }
        var parts = calendar.dateComponents(components, from: date)
        if unit == "quarter", let month = parts.month { parts.month = (month - 1) / 3 * 3 + 1 }
        guard let start = calendar.date(from: parts) else { return nil }
        return Int64((start.timeIntervalSince1970 * 1_000).rounded())
    }

    private static func part(_ op: String, of milliseconds: Int64) -> Int? {
        let date = Date(timeIntervalSince1970: Double(milliseconds) / 1_000)
        let calendar = calendar
        switch op {
        case "$year": return calendar.component(.year, from: date)
        case "$month": return calendar.component(.month, from: date)
        case "$dayOfMonth": return calendar.component(.day, from: date)
        case "$hour": return calendar.component(.hour, from: date)
        case "$isoWeek", "$week": return calendar.component(.weekOfYear, from: date)
        case "$isoWeekYear": return calendar.component(.yearForWeekOfYear, from: date)
        default:
            // MongoDB's $dayOfWeek: 1 = Sunday … 7 = Saturday.
            return Calendar(identifier: .gregorian).dateComponents(in: TimeZone(identifier: "UTC") ?? .gmt, from: date)
                .weekday
        }
    }

    private static func set(_ path: String, _ value: BSONValue, in document: BSONDocument) -> BSONDocument {
        DocumentDiff.apply(DocumentUpdate(set: [(path, value)], unset: []), to: document)
    }
}
