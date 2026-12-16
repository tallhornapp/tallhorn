import BSONCore
import Foundation

/// A widget's data built visually instead of typed (DSH-08): filters, what to group by, what to measure, sort and
/// limit — like the Atlas Charts builder's encode and filter tabs. `ChartPipeline` compiles it to an aggregation
/// pipeline, so the dashboard runs it like any other read-only query.
///
/// Stored in the shared dashboard file, so it's plain text: field paths and filter values as shell literals
/// (`'paid'`, `42`, `true`), parsed exactly (Int64/Decimal128 stay exact) when the pipeline is built.
public struct ChartQuery: Hashable, Sendable {
    public var filters: [ChartFilter]
    /// The category (x axis, pie slices, table rows); nil for a single value (a number widget).
    public var dimension: ChartDimension?
    /// Splits each category into series (colors). Not used by pies or numbers.
    public var series: ChartDimension?
    /// The values (y axis, slice size, number, table columns). Empty for raw rows (tables and scatter plots).
    public var measures: [ChartMeasure]
    /// Raw rows only: the fields to show (tables) or plot (scatter: x then y).
    public var fields: [String]
    public var sort: ChartSort
    /// Top N categories (grouped) or rows (raw); nil for all, up to the widget's row limit.
    public var limit: Int?
    /// With `limit`: fold the remaining categories into one "Other" row (pies turn this on).
    public var showsOthers: Bool

    public init(
        filters: [ChartFilter] = [], dimension: ChartDimension? = nil, series: ChartDimension? = nil,
        measures: [ChartMeasure] = [], fields: [String] = [], sort: ChartSort = .valueDescending,
        limit: Int? = nil, showsOthers: Bool = false
    ) {
        self.filters = filters
        self.dimension = dimension
        self.series = series
        self.measures = measures
        self.fields = fields
        self.sort = sort
        self.limit = limit
        self.showsOthers = showsOthers
    }

    /// Whether it groups (a dimension or a measure) rather than showing raw rows.
    public var isGrouped: Bool { dimension != nil || !measures.isEmpty }

    /// Whether the categories past the top N fold into one "Other" row: only when every value adds up across
    /// categories (counts and sums). The average, minimum or distinct count of the rest isn't the sum of its parts.
    public var foldsOthers: Bool {
        showsOthers && (measures.isEmpty ? [ChartMeasure()] : measures).allSatisfy(\.aggregate.isAdditive)
    }
}

/// A field used as a category, with how its values become categories.
public struct ChartDimension: Hashable, Sendable {
    public var field: String
    public var binning: ChartBinning
    /// How array values count: each element (unwind), the array's length, or one element.
    public var array: ArrayReduction

    public init(field: String, binning: ChartBinning = .none, array: ArrayReduction = .none) {
        self.field = field
        self.binning = binning
        self.array = array
    }
}

public enum ChartBinning: Hashable, Sendable {
    case none
    /// Dates by period (`$dateTrunc`): year, quarter, month, week, day or hour.
    case period(DatePeriod)
    /// Dates by a repeating part: month of year, day of week, hour of day.
    case cyclic(DateCycle)
    /// Numbers in buckets of this size (e.g. 10 → 0, 10, 20…).
    case number(Double)

    /// The largest bin size a dashboard keeps (larger sizes in a shared file are clamped): whole sizes up to it print
    /// exactly.
    public static let maxBinSize = 1e15
}

public enum DatePeriod: String, CaseIterable, Hashable, Sendable {
    case year, quarter, month, week, day, hour
}

public enum DateCycle: String, CaseIterable, Hashable, Sendable {
    case monthOfYear, dayOfWeek, hourOfDay

    var `operator`: String {
        switch self {
        case .monthOfYear: "$month"
        case .dayOfWeek: "$dayOfWeek"
        case .hourOfDay: "$hour"
        }
    }
}

public enum ArrayReduction: Hashable, Sendable {
    case none
    /// One category per element (`$unwind`).
    case unwind
    /// The array's length.
    case length
    /// The element at this index (negative counts from the end).
    case element(Int)
}

/// A value to measure: an aggregation of a field (or the count of documents).
public struct ChartMeasure: Hashable, Sendable {
    public enum Aggregate: String, CaseIterable, Hashable, Sendable {
        case count, countDistinct, sum, mean, min, max

        /// Whether it needs a field (count counts documents).
        public var needsField: Bool { self != .count }
        /// Whether it only makes sense for numbers.
        public var isNumeric: Bool { self == .sum || self == .mean }
        /// Whether the values of separate groups add up to the value of all of them (counts and sums).
        public var isAdditive: Bool { self == .count || self == .sum }
    }

    public var field: String?
    public var aggregate: Aggregate
    /// The column or series name; defaults to e.g. "sum(total)".
    public var label: String?

    public init(field: String? = nil, aggregate: Aggregate = .count, label: String? = nil) {
        self.field = field
        self.aggregate = aggregate
        self.label = label
    }

    /// The row field that holds the value: the label, or e.g. `sum(total)`, as a key the server keeps flat
    /// (`ChartPipeline.key`), so `sum(items.price)` is `sum(items›price)`.
    public var name: String {
        if let label, !label.isEmpty { return ChartPipeline.key(label) }
        switch (aggregate, field) {
        case (.count, _): return "count"
        case (let aggregate, let field?): return "\(aggregate.rawValue)(\(ChartPipeline.key(path: field)))"
        case (let aggregate, nil): return aggregate.rawValue
        }
    }
}

public enum ChartSort: String, CaseIterable, Hashable, Sendable {
    case categoryAscending, categoryDescending, valueAscending, valueDescending
}

/// A condition on one field, like Atlas Charts' filter cards.
public struct ChartFilter: Hashable, Sendable {
    public enum Condition: Hashable, Sendable {
        /// Any of these values (shell literals); empty matches everything.
        case oneOf([String])
        /// None of these values.
        case noneOf([String])
        /// A range; either end may be missing. Values are shell literals (numbers, ISODate(…), strings).
        case between(min: String?, max: String?)
        /// Dates in the last `amount` `unit`s, counted back from when the widget runs.
        case last(Int, DatePeriod)
        case exists(Bool)
        /// Case-insensitive substring (regex-escaped).
        case contains(String)
    }

    public var field: String
    public var condition: Condition

    /// The most units "in the last N units" reaches back (larger amounts in a shared file are clamped): a million
    /// years still fits a BSON date.
    public static let maxAmount = 1_000_000

    public init(field: String, condition: Condition) {
        self.field = field
        self.condition = condition
    }
}

/// Why a chart query can't be built, for the builder to show next to the cause.
public struct ChartQueryError: Error, Hashable, Sendable {
    public var message: String
    public init(_ message: String) { self.message = message }
}

/// Compiles a `ChartQuery` to a pipeline (DSH-08), in the order Atlas Charts documents: filters (`$match`), array
/// reductions (`$unwind`), the grouping (`$group` on the category and series with one accumulator per measure),
/// readable names (`$project`), `$sort` and `$limit`. Raw queries project the chosen fields instead.
///
/// Rows are named for people, not machines: the category is its field path (with its binning), each measure its
/// `ChartMeasure.name`, so a table widget shows them as they are and a chart plots `names(for:)`. Date bins use
/// `$dateFromParts`, which MongoDB 4.4 has (`$dateTrunc` needs 5.0); dates are bucketed in UTC.
public enum ChartPipeline {
    /// The row fields a grouped query produces, for the chart spec and the table.
    public struct Names: Hashable, Sendable {
        public var category: String?
        public var series: String?
        public var values: [String]
    }

    /// The row field that holds unpivoted values (several measures on one chart) and the series that names them.
    public static let valueField = "value"
    public static let measureSeries = "measure"
    /// The category that collects everything past the top N.
    public static var othersLabel: String { String(localized: "chartQuery.others", defaultValue: "Other") }

    public static func names(for query: ChartQuery) -> Names {
        Names(
            category: query.dimension.map(label), series: query.series.map(label),
            values: (query.measures.isEmpty ? [ChartMeasure()] : query.measures).map(\.name))
    }

    /// How a dimension is named in rows and on axes: `createdAt (month)`, `items (length)`, `profile›age`. It's a
    /// row key, so it's made one the server keeps flat (`key(path:)`).
    public static func label(_ dimension: ChartDimension) -> String {
        var name = key(path: dimension.field)
        switch dimension.array {
        case .none, .unwind: break
        case .length: name += " (length)"
        case .element(let index): name += "[\(index)]"
        }
        switch dimension.binning {
        case .none: break
        case .period(let period): name += " (\(period.rawValue))"
        case .cyclic(let cycle): name += " (\(cycle.rawValue))"
        // Not localized: the label is a field name in the shared file and the pipeline.
        case .number(let size):
            let whole = size.rounded() == size ? Int(exactly: size).map(String.init) : nil
            name += " (bins of \(key(whole ?? String(size))))"
        }
        return name
    }

    /// Text as a row key the server keeps as written. `$project` reads dots as a path (nesting the value) and refuses
    /// a leading `$`, so they become look-alikes: "․" (one dot leader) and "＄". Labels and numbers read the same.
    public static func key(_ text: String) -> String {
        var key = text.replacingOccurrences(of: ".", with: "\u{2024}")
        if key.hasPrefix("$") { key = "\u{FF04}" + key.dropFirst() }
        return key
    }

    /// A field path as a row key: its dots read as "›" (`profile›age`), as on axes.
    public static func key(path: String) -> String {
        key(path.replacingOccurrences(of: ".", with: "›"))
    }

    public static func build(_ query: ChartQuery, now: Date = Date(), limit: Int) throws(ChartQueryError)
        -> [BSONDocument]
    {
        var pipeline: [BSONDocument] = []
        if let match = try match(query.filters, now: now), !match.isEmpty {
            pipeline.append(["$match": .document(match)])
        }
        guard query.isGrouped else { return pipeline + (try raw(query, limit: limit)) }
        let names = names(for: query)

        for dimension in [query.dimension, query.series].compactMap({ $0 }) where dimension.array == .unwind {
            pipeline.append(["$unwind": .string("$" + dimension.field)])
        }
        var groupKey: [(String, BSONValue)] = []
        if let dimension = query.dimension { groupKey.append(("c", expression(for: dimension))) }
        if let series = query.series { groupKey.append(("s", expression(for: series))) }
        var group: [(String, BSONValue)] = [("_id", groupKey.isEmpty ? .null : .document(try document(groupKey)))]
        let measures = query.measures.isEmpty ? [ChartMeasure()] : query.measures
        for (index, measure) in measures.enumerated() {
            group.append(("m\(index)", try accumulator(for: measure)))
        }
        pipeline.append(["$group": .document(try document(group))])

        var project: [(String, BSONValue)] = [("_id", .int32(0))]
        if let category = names.category { project.append((category, "$_id.c")) }
        if let series = names.series { project.append((series, "$_id.s")) }
        for (index, measure) in measures.enumerated() {
            let value: BSONValue =
                measure.aggregate == .countDistinct ? ["$size": .string("$m\(index)")] : .string("$m\(index)")
            project.append((names.values[index], value))
        }
        pipeline.append(["$project": .document(try document(project))])

        var sort: [(String, BSONValue)] = []
        switch query.sort {
        case .categoryAscending: if let category = names.category { sort.append((category, 1)) }
        case .categoryDescending: if let category = names.category { sort.append((category, -1)) }
        case .valueAscending: sort.append((names.values[0], 1))
        case .valueDescending: sort.append((names.values[0], -1))
        }
        if let series = names.series, !sort.isEmpty { sort.append((series, 1)) }
        if !sort.isEmpty { pipeline.append(["$sort": .document(try document(sort))]) }
        // "Other" needs every category, so the top N is taken afterwards (`finish`); otherwise the server limits.
        let serverLimit = query.foldsOthers || query.series != nil ? limit : min(query.limit ?? limit, limit)
        pipeline.append(["$limit": .int32(Int32(clamping: max(serverLimit, 1)))])
        return pipeline
    }

    /// Applies what the server can't: the top N categories when there's a series (N categories, not N rows) and
    /// the "Other" row. Rows arrive sorted by `build`'s `$sort`.
    public static func finish(_ rows: [BSONDocument], _ query: ChartQuery) -> [BSONDocument] {
        let names = names(for: query)
        guard query.isGrouped, let limit = query.limit, let category = names.category,
            query.foldsOthers || query.series != nil
        else { return rows }
        var kept: [BSONValue] = []
        for row in rows {
            let value = row[category] ?? .null
            if !kept.contains(value) { kept.append(value) }
        }
        let top = Set(kept.prefix(max(limit, 0)))
        let inside = rows.filter { top.contains($0[category] ?? .null) }
        let outside = rows.filter { !top.contains($0[category] ?? .null) }
        guard query.foldsOthers, !outside.isEmpty else { return inside }
        // One "Other" row (per series) adding up every value (only counts and sums fold); counts stay integers.
        var others: [BSONValue: [BSONDocument]] = [:]
        var order: [BSONValue] = []
        for row in outside {
            let series = names.series.flatMap { row[$0] } ?? .null
            if others[series] == nil { order.append(series) }
            others[series, default: []].append(row)
        }
        let folded = order.map { series -> BSONDocument in
            let group = others[series] ?? []
            var fields: [(String, BSONValue)] = [(category, .string(othersLabel))]
            if let name = names.series { fields.append((name, series)) }
            for name in names.values { fields.append((name, total(group.compactMap { $0[name] }))) }
            return (try? BSONDocument(fields)) ?? BSONDocument()
        }
        return inside + folded
    }

    /// Several measures on one chart become one series per measure: `{c, a: 1, b: 2}` → `{c, measure: "a", value: 1}`,
    /// `{c, measure: "b", value: 2}`.
    public static func unpivot(_ rows: [BSONDocument], _ query: ChartQuery) -> [BSONDocument] {
        let names = names(for: query)
        guard names.values.count > 1, names.series == nil else { return rows }
        return rows.flatMap { row in
            names.values.compactMap { name -> BSONDocument? in
                var fields: [(String, BSONValue)] = []
                if let category = names.category, let value = row[category] { fields.append((category, value)) }
                fields.append((measureSeries, .string(name)))
                fields.append((valueField, row[name] ?? .null))
                return try? BSONDocument(fields)
            }
        }
    }

    /// The chart spec that plots `query`'s rows (after `finish` and `unpivot`) with `mark`.
    public static func chartSpec(for query: ChartQuery, mark: ChartSpec.Mark) -> ChartSpec {
        let names = names(for: query)
        if !query.isGrouped {
            return ChartSpec(mark: mark, x: query.fields.first ?? "_id", y: query.fields.dropFirst().first)
        }
        let category = names.category ?? names.values[0]
        if names.values.count > 1, names.series == nil {
            return ChartSpec(mark: mark, x: category, y: valueField, series: measureSeries)
        }
        return ChartSpec(mark: mark, x: category, y: names.values[0], series: names.series)
    }

    /// Integers add up exactly as Int64; past its range, or with other numbers, the total is a double (as the
    /// server's `$sum` does).
    private static func total(_ values: [BSONValue]) -> BSONValue {
        var sum: Int64 = 0
        for value in values {
            let next: Int64
            switch value {
            case .int32(let v): next = Int64(v)
            case .int64(let v): next = v
            default: return .double(values.compactMap(DashboardData.number).reduce(0, +))
            }
            let (added, overflow) = sum.addingReportingOverflow(next)
            if overflow { return .double(values.compactMap(DashboardData.number).reduce(0, +)) }
            sum = added
        }
        return .int64(sum)
    }

    // MARK: Parts

    private static func raw(_ query: ChartQuery, limit: Int) throws(ChartQueryError) -> [BSONDocument] {
        var stages: [BSONDocument] = []
        let fields = query.fields.filter { !$0.isEmpty }
        if !fields.isEmpty {
            var projection = fields.map { ($0, BSONValue.int32(1)) }
            if !fields.contains("_id") { projection.insert(("_id", .int32(0)), at: 0) }
            stages.append(["$project": .document(try document(projection))])
        }
        if let first = fields.first {
            let direction: BSONValue =
                switch query.sort {
                case .categoryAscending, .valueAscending: 1
                case .categoryDescending, .valueDescending: -1
                }
            stages.append(["$sort": .document(try document([(first, direction)]))])
        }
        stages.append(["$limit": .int32(Int32(clamping: max(min(query.limit ?? limit, limit), 1)))])
        return stages
    }

    private static func list(_ values: BSONValue...) -> BSONValue { .array(BSONDocument(array: values)) }

    /// The value a dimension groups by. A value of the wrong type for its binning or array reduction (a string among
    /// numbers or dates, a scalar where arrays are) gets no category rather than failing the whole widget: no bin
    /// (null), no elements (length 0, no element). `$isNumber`, `$isArray` and `$type` are all in MongoDB 4.4.
    static func expression(for dimension: ChartDimension) -> BSONValue {
        var value: BSONValue = .string("$" + dimension.field)
        switch dimension.array {
        case .none, .unwind: break
        case .length: value = ["$size": arrayOrEmpty(value)]
        case .element(let index): value = ["$arrayElemAt": list(arrayOrEmpty(value), .int32(Int32(clamping: index)))]
        }
        switch dimension.binning {
        case .none:
            return value
        case .period(let period):
            return ifDate(value, then: ["$dateFromParts": .document(dateParts(value, period))])
        case .cyclic(let cycle):
            return ifDate(value, then: .document((try? BSONDocument([(cycle.operator, value)])) ?? BSONDocument()))
        case .number(let size):
            let step = BSONValue.double(size > 0 && size.isFinite ? size : 1)
            let bin: BSONValue = ["$multiply": list(["$floor": ["$divide": list(value, step)]], step)]
            return ["$cond": list(["$isNumber": value], bin, .null)]
        }
    }

    private static func arrayOrEmpty(_ value: BSONValue) -> BSONValue {
        ["$cond": list(["$isArray": list(value)], value, .array(BSONDocument()))]
    }

    /// `then` for the types the date operators take (dates, timestamps, ObjectIds), else null.
    private static func ifDate(_ value: BSONValue, then: BSONValue) -> BSONValue {
        ["$cond": list(["$in": list(["$type": value], list("date", "timestamp", "objectId"))], then, .null)]
    }

    /// `$dateFromParts` arguments for the start of `period` containing `date` (UTC).
    private static func dateParts(_ date: BSONValue, _ period: DatePeriod) -> BSONDocument {
        let year: BSONValue = ["$year": date]
        switch period {
        case .year:
            return ["year": year]
        case .quarter:
            // First month of the quarter: floor((month − 1) / 3) × 3 + 1.
            let month: BSONValue = [
                "$toInt": [
                    "$add": list(
                        [
                            "$multiply": list(
                                ["$floor": ["$divide": list(["$subtract": list(["$month": date], 1)], 3)]], 3)
                        ],
                        1)
                ]
            ]
            return ["year": year, "month": month]
        case .month:
            return ["year": year, "month": ["$month": date]]
        case .week:
            return ["isoWeekYear": ["$isoWeekYear": date], "isoWeek": ["$isoWeek": date]]
        case .day:
            return ["year": year, "month": ["$month": date], "day": ["$dayOfMonth": date]]
        case .hour:
            return ["year": year, "month": ["$month": date], "day": ["$dayOfMonth": date], "hour": ["$hour": date]]
        }
    }

    private static func accumulator(for measure: ChartMeasure) throws(ChartQueryError) -> BSONValue {
        let field: BSONValue
        if measure.aggregate.needsField {
            guard let path = measure.field, !path.isEmpty else {
                throw ChartQueryError(
                    String(
                        localized: "chartQuery.chooseTheFieldTo",
                        defaultValue: "Choose the field to \(measure.aggregate.rawValue)."))
            }
            field = .string("$" + path)
        } else {
            field = .null
        }
        return switch measure.aggregate {
        case .count: ["$sum": 1]
        case .countDistinct: ["$addToSet": field]
        case .sum: ["$sum": field]
        case .mean: ["$avg": field]
        case .min: ["$min": field]
        case .max: ["$max": field]
        }
    }

    static func match(_ filters: [ChartFilter], now: Date) throws(ChartQueryError) -> BSONDocument? {
        var clauses: [(String, BSONValue)] = []
        for filter in filters where !filter.field.isEmpty {
            guard let condition = try condition(filter.condition, now: now) else { continue }
            clauses.append((filter.field, condition))
        }
        guard !clauses.isEmpty else { return nil }
        // Two filters on one field must both hold, so each goes into its own $and clause.
        if Set(clauses.map(\.0)).count != clauses.count {
            var all: [BSONValue] = []
            for clause in clauses { all.append(.document(try document([clause]))) }
            return ["$and": .array(BSONDocument(array: all))]
        }
        return try document(clauses)
    }

    private static func condition(_ condition: ChartFilter.Condition, now: Date) throws(ChartQueryError) -> BSONValue? {
        switch condition {
        case .oneOf(let values):
            guard !values.isEmpty else { return nil }
            return ["$in": .array(BSONDocument(array: try values.map(literal)))]
        case .noneOf(let values):
            guard !values.isEmpty else { return nil }
            return ["$nin": .array(BSONDocument(array: try values.map(literal)))]
        case .between(let min, let max):
            var bounds: [(String, BSONValue)] = []
            if let min, !min.isEmpty { bounds.append(("$gte", try literal(min))) }
            if let max, !max.isEmpty { bounds.append(("$lte", try literal(max))) }
            return bounds.isEmpty ? nil : .document(try document(bounds))
        case .last(let amount, let period):
            return ["$gte": .date(milliseconds(start(of: amount, period, before: now)))]
        case .exists(let exists):
            return ["$exists": .bool(exists)]
        case .contains(let text):
            guard !text.isEmpty else { return nil }
            return ["$regex": .string(NSRegularExpression.escapedPattern(for: text)), "$options": "i"]
        }
    }

    /// `amount` periods before `now` (UTC calendar arithmetic), reaching back at most `ChartFilter.maxAmount` periods.
    static func start(of amount: Int, _ period: DatePeriod, before now: Date) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        let component: Calendar.Component
        // Capped, so the quarters below can't overflow and the date stays within what BSON holds.
        var value = -min(max(amount, 0), ChartFilter.maxAmount)
        switch period {
        case .year: component = .year
        case .quarter:
            component = .month
            value *= 3
        case .month: component = .month
        case .week: component = .weekOfYear
        case .day: component = .day
        case .hour: component = .hour
        }
        return calendar.date(byAdding: component, value: value, to: now) ?? now
    }

    /// A date as BSON milliseconds, held to the range BSON dates have.
    static func milliseconds(_ date: Date) -> Int64 {
        let milliseconds = (date.timeIntervalSince1970 * 1_000).rounded()
        return Int64(exactly: milliseconds) ?? (milliseconds < 0 ? .min : .max)
    }

    /// A filter value typed as shell syntax: `'paid'`, `42`, `NumberLong("…")`, `ISODate("…")`, `true`. Other text
    /// is taken as a string, so `paid` works too.
    static func literal(_ text: String) throws(ChartQueryError) -> BSONValue {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ChartQueryError(
                String(localized: "chartQuery.aFilterValueIs", defaultValue: "A filter value is empty."))
        }
        if let value = try? ShellParser().parseValue(trimmed) { return value }
        return .string(trimmed)
    }

    private static func document(_ pairs: [(String, BSONValue)]) throws(ChartQueryError) -> BSONDocument {
        do {
            return try BSONDocument(pairs)
        } catch {
            throw ChartQueryError(
                String(localized: "chartQuery.aFieldNameIsnt", defaultValue: "A field name isn't valid."))
        }
    }
}
