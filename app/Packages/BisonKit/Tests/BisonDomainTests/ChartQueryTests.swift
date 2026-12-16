import BSONCore
import Foundation
import SuiteTestSupport
import Testing

@testable import BisonDomain

private let orders = SampleData.documents[MongoNamespace(database: "qa_shop", collection: "orders")] ?? []
private let users = SampleData.documents[MongoNamespace(database: "qa_shop", collection: "users")] ?? []

private func run(_ query: ChartQuery, on documents: [BSONDocument] = orders, limit: Int = 1_000) throws
    -> [BSONDocument]
{
    ChartPipeline.finish(InMemoryQuery.run(try ChartPipeline.build(query, limit: limit), on: documents), query)
}

private func list(_ values: BSONValue...) -> BSONValue { .array(BSONDocument(array: values)) }

@Test("a category and a count become $group, readable names, sort and limit", .spec("DSH-08"))
func chartPipelineShape() throws {
    let query = ChartQuery(dimension: ChartDimension(field: "status"), limit: 3)
    let pipeline = try ChartPipeline.build(query, limit: 1_000)
    #expect(pipeline.map { $0.keys.first } == ["$group", "$project", "$sort", "$limit"])
    #expect(pipeline[0]["$group"] == .document(["_id": ["c": "$status"], "m0": ["$sum": 1]]))
    #expect(pipeline[1]["$project"] == .document(["_id": .int32(0), "status": "$_id.c", "count": "$m0"]))
    #expect(pipeline[2]["$sort"] == .document(["count": -1]))  // value, descending: Atlas's default
    #expect(pipeline[3]["$limit"] == .int32(3))

    let rows = try run(query)
    #expect(rows.count == 3 && rows.allSatisfy { $0["count"] == .int32(48) })
    #expect(ChartPipeline.names(for: query) == ChartPipeline.Names(category: "status", series: nil, values: ["count"]))
    #expect(ChartPipeline.chartSpec(for: query, mark: .bar) == ChartSpec(mark: .bar, x: "status", y: "count"))
}

@Test("measures aggregate fields exactly, with distinct counts and labels", .spec("DSH-08"))
func chartMeasures() throws {
    let query = ChartQuery(
        dimension: ChartDimension(field: "status"),
        measures: [
            ChartMeasure(field: "total", aggregate: .sum), ChartMeasure(field: "total", aggregate: .mean),
            ChartMeasure(field: "total", aggregate: .min), ChartMeasure(field: "total", aggregate: .max),
            ChartMeasure(field: "userEmail", aggregate: .countDistinct, label: "Buyers"), ChartMeasure(),
        ], sort: .categoryAscending)
    #expect(
        ChartPipeline.names(for: query).values
            == ["sum(total)", "mean(total)", "min(total)", "max(total)", "Buyers", "count"])
    let rows = try run(query)
    #expect(rows.map { $0["status"] } == ["failed", "new", "paid", "refunded", "shipped"])
    #expect(rows.allSatisfy { $0["count"] == .int32(48) && $0["Buyers"] == .int32(24) })
    #expect(rows.first?["min(total)"].map { if case .decimal128 = $0 { true } else { false } } == true)
    // Several values on one chart become one series per value.
    let spec = ChartPipeline.chartSpec(for: query, mark: .line)
    #expect(spec == ChartSpec(mark: .line, x: "status", y: "value", series: "measure"))
    let unpivoted = ChartPipeline.unpivot(rows, query)
    #expect(unpivoted.count == rows.count * 6)
    #expect(unpivoted.first?.keys == ["status", "measure", "value"])
    #expect(ChartPipeline.unpivot(rows, ChartQuery(dimension: ChartDimension(field: "status"))) == rows)

    #expect(throws: ChartQueryError.self) {
        try ChartPipeline.build(ChartQuery(measures: [ChartMeasure(aggregate: .sum)]), limit: 10)
    }
    // A number widget: one group, one value.
    let total = try run(ChartQuery(measures: [ChartMeasure()]))
    #expect(total == [["count": .int32(240)]])
}

@Test("dates bin by period with $dateFromParts (MongoDB 4.4) and by cycle", .spec("DSH-08"))
func chartDateBins() throws {
    for (period, count) in [(DatePeriod.year, 1), (.quarter, 1), (.month, 1), (.week, 1), (.day, 1), (.hour, 4)] {
        let query = ChartQuery(
            dimension: ChartDimension(field: "createdAt", binning: .period(period)), sort: .categoryAscending)
        let pipeline = try ChartPipeline.build(query, limit: 1_000)
        #expect(!"\(pipeline)".contains("dateTrunc"))
        let rows = try run(query)
        #expect(rows.count == count, "\(period)")
        #expect(
            rows.first?["createdAt (\(period.rawValue))"].map { if case .date = $0 { true } else { false } } == true)
    }
    let hours = try run(
        ChartQuery(
            dimension: ChartDimension(field: "createdAt", binning: .cyclic(.hourOfDay)), sort: .categoryAscending))
    #expect(hours.map { $0["createdAt (hourOfDay)"] } == [.int32(0), .int32(1), .int32(2), .int32(3)])
    let weekday = try run(ChartQuery(dimension: ChartDimension(field: "createdAt", binning: .cyclic(.dayOfWeek))))
    #expect(weekday.count == 1)
    let months = try run(ChartQuery(dimension: ChartDimension(field: "createdAt", binning: .cyclic(.monthOfYear))))
    #expect(months.first?["createdAt (monthOfYear)"] == .int32(1))
    // Quarters start on their first month.
    let q2: BSONDocument = ["t": .date(1_778_000_000_000)]  // 2026-05-05
    let quarter = InMemoryExpression.evaluate(
        ChartPipeline.expression(for: ChartDimension(field: "t", binning: .period(.quarter))), in: q2)
    #expect(quarter == .date(1_775_001_600_000))  // 2026-04-01
}

@Test("numbers bin by size; arrays unwind, measure their length or pick an element", .spec("DSH-08"))
func chartNumbersAndArrays() throws {
    let bins = try run(
        ChartQuery(dimension: ChartDimension(field: "profile.age", binning: .number(10)), sort: .categoryAscending),
        on: users)
    #expect(
        bins.map { $0["profile›age (bins of 10)"] } == [
            .double(10), .double(20), .double(30), .double(40), .double(50), .double(60), .double(70),
        ])
    let lengths = try run(
        ChartQuery(dimension: ChartDimension(field: "items", array: .length), sort: .categoryAscending))
    #expect(lengths.map { $0["items (length)"] } == [.int32(1), .int32(2), .int32(3)])
    let unwound = try run(ChartQuery(dimension: ChartDimension(field: "profile.tags", array: .unwind)), on: users)
    #expect(unwound.count == 2 && unwound.allSatisfy { $0["count"] == .int32(120) })
    let first = try run(ChartQuery(dimension: ChartDimension(field: "profile.tags", array: .element(0))), on: users)
    #expect(first.map { $0["profile›tags[0]"] } == ["a"])
    // A row key: the bin size's decimal point is a look-alike, so the server doesn't nest the column.
    #expect(
        ChartPipeline.label(ChartDimension(field: "t", binning: .number(2.5))) == "t (bins of 2\u{2024}5)")
}

@Test("a series splits categories; top N counts categories and can fold the rest into Other", .spec("DSH-08"))
func chartSeriesAndOthers() throws {
    let query = ChartQuery(
        dimension: ChartDimension(field: "status"), series: ChartDimension(field: "createdAt", binning: .period(.year)),
        sort: .categoryAscending, limit: 2)
    let pipeline = try ChartPipeline.build(query, limit: 1_000)
    #expect(pipeline.last?["$limit"] == .int32(1_000))  // N categories, not N rows: cut after the query
    #expect(pipeline.dropLast().last?["$sort"] == .document(["status": 1, "createdAt (year)": 1]))
    let rows = try run(query)
    #expect(Set(rows.compactMap { $0["status"] }) == ["failed", "new"])
    #expect(ChartPipeline.chartSpec(for: query, mark: .bar).series == "createdAt (year)")

    let others = ChartQuery(
        dimension: ChartDimension(field: "status"), sort: .categoryAscending, limit: 2, showsOthers: true)
    let folded = try run(others)
    #expect(folded.map { $0["status"] } == ["failed", "new", "Other"])
    #expect(folded.last?["count"] == .int64(144))
    // Nothing to fold, and sums of doubles stay doubles.
    let few = ChartQuery(dimension: ChartDimension(field: "status"), limit: 9, showsOthers: true)
    #expect(try run(few).count == 5)
    let sums = ChartQuery(
        dimension: ChartDimension(field: "status"), measures: [ChartMeasure(field: "total", aggregate: .sum)],
        sort: .categoryAscending, limit: 1, showsOthers: true)
    let summed = try run(sums)
    #expect(summed.last?["status"] == "Other")
    #expect(summed.last?["sum(total)"].map { if case .double = $0 { true } else { false } } == true)
}

@Test("raw rows project, sort and limit the chosen fields", .spec("DSH-08"))
func chartRawRows() throws {
    let query = ChartQuery(fields: ["total", "status"], sort: .categoryDescending, limit: 3)
    let pipeline = try ChartPipeline.build(query, limit: 1_000)
    #expect(pipeline.map { $0.keys.first } == ["$project", "$sort", "$limit"])
    let rows = try run(query)
    #expect(rows.count == 3 && rows.first?.keys == ["status", "total"] || rows.first?.keys == ["total", "status"])
    #expect(ChartPipeline.chartSpec(for: query, mark: .point) == ChartSpec(mark: .point, x: "total", y: "status"))
    #expect(try ChartPipeline.build(ChartQuery(sort: .valueAscending), limit: 5).map { $0.keys.first } == ["$limit"])
    let ids = try ChartPipeline.build(ChartQuery(fields: ["_id", "a"], sort: .valueAscending), limit: 5)
    #expect(ids.first?["$project"] == .document(["_id": .int32(1), "a": .int32(1)]))
}

@Test("filters become one $match, with exact values and relative dates", .spec("DSH-08"))
func chartFilters() throws {
    let now = Date(timeIntervalSince1970: 1_767_225_600 + 3 * 3_600)  // 2026-01-01T03:00Z
    let filters = [
        ChartFilter(field: "status", condition: .oneOf(["'paid'", "shipped"])),
        ChartFilter(field: "total", condition: .between(min: "10", max: "NumberDecimal(\"200.50\")")),
        ChartFilter(field: "createdAt", condition: .last(2, .hour)),
        ChartFilter(field: "note", condition: .exists(false)),
        ChartFilter(field: "userEmail", condition: .contains("user1.")),
        ChartFilter(field: "status", condition: .noneOf(["'new'"])),
        ChartFilter(field: "ignored", condition: .oneOf([])),
        ChartFilter(field: "", condition: .exists(true)),
    ]
    let match = try #require(try ChartPipeline.match(filters, now: now))
    guard case .array(let clauses)? = match["$and"] else {
        Issue.record("two filters on status need $and")
        return
    }
    #expect(clauses.count == 6)
    let total = clauses.values.compactMap { value -> BSONValue? in
        if case .document(let clause) = value { return clause["total"] }
        return nil
    }.first
    #expect(total == ["$gte": 10, "$lte": .decimal128(Decimal128("200.50") ?? Decimal128(low: 0, high: 0))])
    let rows = try run(ChartQuery(filters: filters, dimension: ChartDimension(field: "status")))
    #expect(rows.allSatisfy { $0["status"] == "paid" || $0["status"] == "shipped" })

    let single = try #require(
        try ChartPipeline.match([ChartFilter(field: "n", condition: .between(min: "", max: "5"))], now: now))
    #expect(single == ["n": ["$lte": 5]])
    #expect(
        try ChartPipeline.match([ChartFilter(field: "n", condition: .between(min: nil, max: nil))], now: now) == nil)
    #expect(try ChartPipeline.match([ChartFilter(field: "n", condition: .contains(""))], now: now) == nil)
    #expect(
        try ChartPipeline.match([ChartFilter(field: "s", condition: .contains("a.b"))], now: now)
            == ["s": ["$regex": "a\\.b", "$options": "i"]])
    #expect(throws: ChartQueryError.self) {
        try ChartPipeline.match([ChartFilter(field: "s", condition: .oneOf([" "]))], now: now)
    }
    #expect(try ChartPipeline.literal("true") == .bool(true))
    #expect(try ChartPipeline.literal("pro plan") == "pro plan")
    for (period, amount) in [(DatePeriod.year, 1), (.quarter, 1), (.month, 2), (.week, 1), (.day, 3)] {
        #expect(ChartPipeline.start(of: amount, period, before: now) < now)
    }
}

@Test("built widgets round-trip through the dashboard file", .spec("DSH-08", "DSH-01"))
func chartFileRoundTrip() throws {
    let chart = ChartQuery(
        filters: [
            ChartFilter(field: "a", condition: .oneOf(["'x'"])), ChartFilter(field: "b", condition: .noneOf(["1"])),
            ChartFilter(field: "c", condition: .between(min: "1", max: nil)),
            ChartFilter(field: "d", condition: .last(7, .day)), ChartFilter(field: "e", condition: .exists(true)),
            ChartFilter(field: "f", condition: .contains("z")),
        ],
        dimension: ChartDimension(field: "t", binning: .period(.month), array: .unwind),
        series: ChartDimension(field: "s", binning: .cyclic(.dayOfWeek), array: .element(-1)),
        measures: [ChartMeasure(field: "n", aggregate: .sum, label: "Total")], sort: .categoryAscending, limit: 5,
        showsOthers: true)
    let widgets = [
        DashboardWidget(
            id: "w", title: "Built", kind: .chart(ChartSpec(mark: .bar, x: "", y: nil)),
            source: DataSource(connection: "c", database: "d", collection: "o", query: "[]", chart: chart)),
        DashboardWidget(
            id: "v", title: "Bins", kind: .table(TableSpec()),
            source: DataSource(
                connection: "c", database: "d", collection: "o", query: "[]",
                chart: ChartQuery(
                    dimension: ChartDimension(field: "n", binning: .number(5), array: .length), fields: ["x"]))),
    ]
    let dashboard = Dashboard(title: "Built", widgets: widgets)
    let data = DashboardFile.encode(dashboard)
    #expect(try DashboardFile.decode(data) == dashboard)
    let text = try #require(String(data: data, encoding: .utf8))
    #expect(text.contains(#""binning" : "period""#) && text.contains(#""aggregate" : "sum""#))

    func refused(_ build: String) -> Bool {
        let json = #"""
            { "format": "tallhorn.dashboard", "version": 1, "title": "x", "widgets": [{ "id": "a", "title": "t",
              "type": "table", "source": { "connection": "c", "database": "d", "query": "[]", "build": \#(build) } }] }
            """#
        return (try? DashboardFile.decode(Data(json.utf8))) == nil
    }
    #expect(refused(#"{ "dimension": { "field": "t", "binning": "period", "unit": "fortnight" } }"#))
    #expect(refused(#"{ "dimension": { "field": "t", "binning": "cyclic", "unit": "minuteOfHour" } }"#))
    #expect(refused(#"{ "dimension": { "field": "t", "binning": "number", "size": 0 } }"#))
    #expect(refused(#"{ "dimension": { "field": "t", "binning": "log" } }"#))
    #expect(refused(#"{ "dimension": { "field": "t", "array": "flatten" } }"#))
    #expect(refused(#"{ "measures": [{ "aggregate": "median" }] }"#))
    #expect(refused(#"{ "filters": [{ "field": "a", "type": "near" }] }"#))
    #expect(refused(#"{ "filters": [{ "field": "a", "type": "last", "unit": "eon" }] }"#))
    #expect(!refused(#"{ "sort": "sideways", "limit": 99999 }"#))
}

// MARK: - Untrusted builds (DSH-05): values that would trap, names the server would nest

/// The keys of every `stage` document in `pipeline` (the names the server writes or sorts by).
private func keys(of stage: String, in pipeline: [BSONDocument]) -> [String] {
    pipeline.compactMap { $0[stage] }.flatMap { value -> [String] in
        if case .document(let document) = value { return document.keys }
        return []
    }
}

/// An expression or pipeline as shell text, to look for operators in.
private func text(_ value: BSONValue) -> String { ShellSyntax.render(value, style: .compact) }
private func text(_ pipeline: [BSONDocument]) -> String {
    text(.array(BSONDocument(array: pipeline.map { .document($0) })))
}

@Test(
    "values in a widget's build can't crash Tallhorn: indexes, bin sizes, date ranges and limits stay in range",
    .spec("DSH-08", "DSH-05"))
func chartPipelineHoldsValuesInRange() throws {
    let now = Date(timeIntervalSince1970: 1_767_225_600)
    // `$arrayElemAt` takes a 32-bit index.
    for index in [3_000_000_000, Int.max, Int.min] {
        let element = ChartPipeline.expression(for: ChartDimension(field: "tags", array: .element(index)))
        #expect(text(element).contains(index > 0 ? "2147483647" : "-2147483648"), "\(text(element))")
        _ = try ChartPipeline.build(
            ChartQuery(dimension: ChartDimension(field: "tags", array: .element(index))), limit: 10)
    }
    // Bin sizes past Int's range are labeled as they are.
    for size in [1e19, 9.3e18, Double.greatestFiniteMagnitude] {
        let dimension = ChartDimension(field: "n", binning: .number(size))
        #expect(ChartPipeline.label(dimension).hasPrefix("n (bins of "))
        _ = try ChartPipeline.build(ChartQuery(dimension: dimension), limit: 10)
    }
    #expect(ChartPipeline.label(ChartDimension(field: "n", binning: .number(1e15))) == "n (bins of 1000000000000000)")
    // "In the last N units" reaching back further than BSON dates go.
    for (amount, period) in [
        (1_000_000_000_000_000, DatePeriod.day), (1_000_000_000, .year), (Int.max, .quarter), (Int.max, .hour),
    ] {
        let match = try #require(
            try ChartPipeline.match([ChartFilter(field: "t", condition: .last(amount, period))], now: now))
        guard case .document(let range)? = match["t"], case .date(let start)? = range["$gte"] else {
            Issue.record("expected a date range, got \(match)")
            continue
        }
        #expect(start < 1_767_225_600_000, "\(amount) \(period)")
    }
    #expect(ChartPipeline.start(of: Int.max, .year, before: now) < now)
    #expect(ChartPipeline.milliseconds(Date(timeIntervalSince1970: 1e17)) == .max)
    #expect(ChartPipeline.milliseconds(Date(timeIntervalSince1970: -1e17)) == .min)
    // Limits past Int32, or not positive.
    #expect(try ChartPipeline.build(ChartQuery(fields: ["a"]), limit: Int.max).last?["$limit"] == .int32(.max))
    #expect(try ChartPipeline.build(ChartQuery(fields: ["a"], limit: -5), limit: 10).last?["$limit"] == .int32(1))
    let grouped = ChartQuery(dimension: ChartDimension(field: "a"), limit: .min)
    #expect(try ChartPipeline.build(grouped, limit: .max).last?["$limit"] == .int32(1))
    let negative = ChartQuery(dimension: ChartDimension(field: "a"), limit: -1, showsOthers: true)
    #expect(ChartPipeline.finish([["a": 1, "count": 1]], negative).map { $0["a"] } == ["Other"])
}

@Test("a NUL in a field name or label is refused with a message, not a crash", .spec("DSH-08", "DSH-05"))
func chartPipelineRefusesNULNames() {
    let nul = "a\u{0}"
    let queries = [
        ChartQuery(fields: [nul]),
        ChartQuery(fields: ["ok", nul]),
        ChartQuery(dimension: ChartDimension(field: nul)),
        ChartQuery(dimension: ChartDimension(field: "a"), measures: [ChartMeasure(label: nul)]),
        ChartQuery(filters: [ChartFilter(field: nul, condition: .exists(true))]),
    ]
    for query in queries {
        #expect(throws: ChartQueryError.self) { try ChartPipeline.build(query, limit: 10) }
    }
}

@Test(
    "rows are named with keys the server keeps flat: nested fields, labels with dots or a leading $, decimal bins",
    .spec("DSH-08"))
func chartPipelineFlatNames() throws {
    let query = ChartQuery(
        dimension: ChartDimension(field: "profile.age", binning: .number(2.5)),
        series: ChartDimension(field: "plan"),
        measures: [
            ChartMeasure(field: "profile.age", aggregate: .sum),
            ChartMeasure(field: "profile.age", aggregate: .mean, label: "Avg. age"),
            ChartMeasure(label: "$ count"),
        ], sort: .valueDescending)
    let names = ChartPipeline.names(for: query)
    #expect(names.category == "profile›age (bins of 2\u{2024}5)")
    #expect(names.values == ["sum(profile›age)", "Avg\u{2024} age", "\u{FF04} count"])
    let pipeline = try ChartPipeline.build(query, limit: 100)
    for stage in ["$project", "$sort"] {
        let written = keys(of: stage, in: pipeline)
        #expect(!written.isEmpty && written.allSatisfy { !$0.contains(".") && !$0.hasPrefix("$") }, "\(written)")
    }
    // The rows a grouped table shows carry those names.
    let rows = try run(query, on: users)
    #expect(rows.first?.keys == ["profile›age (bins of 2\u{2024}5)", "plan"] + names.values)
}

@Test("Other adds up counts and sums without overflowing; integers that fit stay exact", .spec("DSH-08"))
func chartOthersTotals() {
    let name = "sum(n)"
    let query = ChartQuery(
        dimension: ChartDimension(field: "c"), measures: [ChartMeasure(field: "n", aggregate: .sum)],
        sort: .categoryAscending, limit: 1, showsOthers: true)
    let huge: [BSONDocument] = [["c": "a", name: 1], ["c": "b", name: .int64(.max)], ["c": "c", name: .int64(.max)]]
    let folded = ChartPipeline.finish(huge, query)
    #expect(folded.map { $0["c"] } == ["a", "Other"])
    #expect(folded.last?[name] == .double(Double(Int64.max) * 2))
    let small: [BSONDocument] = [["c": "a", name: 1], ["c": "b", name: .int64(5)], ["c": "c", name: .int32(7)]]
    #expect(ChartPipeline.finish(small, query).last?[name] == .int64(12))
}

@Test("Other folds only values that add up (counts and sums), and every one of them", .spec("DSH-08"))
func chartOthersOnlyAdditive() throws {
    // An average, minimum, maximum or distinct count of the rest isn't the sum of the rows: no Other row, and the
    // server takes the top N.
    for aggregate in [ChartMeasure.Aggregate.mean, .min, .max, .countDistinct] {
        let query = ChartQuery(
            dimension: ChartDimension(field: "status"), measures: [ChartMeasure(field: "total", aggregate: aggregate)],
            sort: .categoryAscending, limit: 2, showsOthers: true)
        #expect(!query.foldsOthers)
        #expect(try ChartPipeline.build(query, limit: 1_000).last?["$limit"] == .int32(2))
        #expect(try run(query).map { $0["status"] } == ["failed", "new"], "\(aggregate)")
    }
    // A count and a sum: Other has both.
    let both = ChartQuery(
        dimension: ChartDimension(field: "plan"),
        measures: [ChartMeasure(), ChartMeasure(field: "profile.age", aggregate: .sum)], sort: .categoryAscending,
        limit: 2, showsOthers: true)
    #expect(both.foldsOthers)
    let rows = try run(both, on: users)
    #expect(rows.map { $0["plan"] } == ["enterprise", "free", "Other"])
    let rest = (0..<120).filter { [1, 2].contains($0 % 4) }  // pro and team
    #expect(rows.last?["count"] == .int64(Int64(rest.count)))
    #expect(rows.last?["sum(profile›age)"] == .int64(Int64(rest.map { 18 + $0 % 60 }.reduce(0, +))))
}

@Test(
    "a value of another type gets no category instead of failing the widget: bins, date parts, lengths, elements",
    .spec("DSH-08"))
func chartMixedTypes() throws {
    let documents: [BSONDocument] = [
        ["n": 12, "t": .date(1_767_225_600_000), "a": .array(BSONDocument(array: [1, 2]))],
        ["n": "twelve", "t": "yesterday", "a": "not an array"],
        ["n": 17.5, "t": .date(1_767_312_000_000), "a": .array(BSONDocument(array: [3]))],
    ]
    func counts(_ dimension: ChartDimension) throws -> [BSONValue: BSONValue] {
        let label = ChartPipeline.label(dimension)
        var counts: [BSONValue: BSONValue] = [:]
        for row in try run(ChartQuery(dimension: dimension), on: documents) {
            counts[row[label] ?? .null] = row["count"]
        }
        return counts
    }
    #expect(try counts(ChartDimension(field: "n", binning: .number(10))) == [.null: .int32(1), .double(10): .int32(2)])
    let days = try counts(ChartDimension(field: "t", binning: .period(.day)))
    #expect(days.count == 3 && days[.null] == .int32(1))
    #expect(
        try counts(ChartDimension(field: "t", binning: .cyclic(.hourOfDay))) == [
            .int32(0): .int32(2), .null: .int32(1),
        ])
    #expect(
        try counts(ChartDimension(field: "a", array: .length)) == [
            .int32(2): .int32(1), .int32(0): .int32(1), .int32(1): .int32(1),
        ])
    #expect(
        try counts(ChartDimension(field: "a", array: .element(0))) == [
            .int32(1): .int32(1), .null: .int32(1), .int32(3): .int32(1),
        ])
    // The guards MongoDB 4.4 has, so the server never divides a string or reads a date from one.
    let bins = try ChartPipeline.build(
        ChartQuery(dimension: ChartDimension(field: "n", binning: .number(10))), limit: 10)
    #expect(text(bins).contains("$isNumber") && text(bins).contains("$cond"))
    let dates = text(ChartPipeline.expression(for: ChartDimension(field: "t", binning: .period(.month))))
    #expect(dates.contains("$type") && !dates.contains("$dateTrunc"))
    #expect(text(ChartPipeline.expression(for: ChartDimension(field: "a", array: .length))).contains("$isArray"))
}
