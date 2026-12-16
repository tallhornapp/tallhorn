import BSONCore
import Foundation
import SuiteTestSupport
import Testing

@testable import BisonDomain

private let orders = DataSource(
    connection: "orders-prod", database: "shop", collection: "orders",
    query: "db.orders.aggregate([{ $group: { _id: '$status', n: { $sum: 1 } } }])")

private let sample = Dashboard(
    title: "Orders", refresh: .fiveMinutes,
    widgets: [
        DashboardWidget(
            id: "a1", title: "By status", kind: .chart(ChartSpec(mark: .bar, x: "_id", y: "n")), source: orders),
        DashboardWidget(
            id: "b2", title: "Latest", kind: .table(TableSpec(columns: ["_id", "total"])), source: orders, width: 4,
            height: .large),
        DashboardWidget(
            id: "c3", title: "Total", kind: .metric(MetricSpec(field: "n", unit: "orders")), source: orders, width: 1),
        DashboardWidget(id: "d4", title: "Notes", kind: .text("**Paid** only"), source: nil, width: 1, height: .small),
    ])

// MARK: - File format (DSH-01)

@Test("a dashboard round-trips through its file exactly, and saving twice writes the same bytes", .spec("DSH-01"))
func dashboardFileRoundTrip() throws {
    let data = DashboardFile.encode(sample)
    #expect(try DashboardFile.decode(data) == sample)
    #expect(DashboardFile.encode(try DashboardFile.decode(data)) == data)
    let text = try #require(String(data: data, encoding: .utf8))
    #expect(text.hasSuffix("}\n"))
    #expect(text.contains(#""format" : "tallhorn.dashboard""#))
    #expect(text.contains(#""connection" : "orders-prod""#))
    // Nothing local or secret is in a shared file: no timestamps, ids of local connections or URIs.
    #expect(!text.contains("mongodb://") && !text.contains("createdAt") && !text.contains("updatedAt"))
}

@Test("reading a shared file is strict: foreign, newer, unknown and oversized files are refused", .spec("DSH-01"))
func dashboardFileRefusals() throws {
    func code(_ json: String) -> DashboardFileError.Code? {
        do {
            _ = try DashboardFile.decode(Data(json.utf8))
            return nil
        } catch {
            return error.code
        }
    }
    #expect(code("[]") == .notADashboard)
    #expect(code(#"{ "format": "other", "version": 1 }"#) == .notADashboard)
    // The format's name before 1.4.0.
    #expect(code(#"{ "format": "bison.dashboard", "version": 1, "title": "x", "widgets": [] }"#) == .notADashboard)
    #expect(code(#"{ "format": "tallhorn.dashboard", "version": 2, "title": "x", "widgets": [] }"#) == .newerVersion(2))
    #expect(code(#"{ "format": "tallhorn.dashboard", "version": 1, "widgets": [] }"#) == .invalid)
    let unknown = #"""
        { "format": "tallhorn.dashboard", "version": 1, "title": "x",
          "widgets": [{ "id": "a", "title": "t", "type": "map", "source": { "connection": "c", "database": "d", "query": "{}" } }] }
        """#
    #expect(code(unknown) == .invalid)
    let noSource = #"""
        { "format": "tallhorn.dashboard", "version": 1, "title": "x", "widgets": [{ "id": "a", "title": "t", "type": "table" }] }
        """#
    #expect(code(noSource) == .invalid)
    let badMark = #"""
        { "format": "tallhorn.dashboard", "version": 1, "title": "x", "widgets": [{ "id": "a", "title": "t", "type": "chart",
          "chart": { "mark": "donut", "x": "a" }, "source": { "connection": "c", "database": "d", "query": "{}" } }] }
        """#
    #expect(code(badMark) == .invalid)
    #expect(code(String(repeating: " ", count: DashboardFile.maxBytes + 1)) == .invalid)
    do {
        _ = try DashboardFile.decode(Data(#"{ "format": "tallhorn.dashboard", "version": 1, "widgets": [] }"#.utf8))
    } catch {
        #expect(error.message.contains("title"))
    }
}

@Test("sizes are clamped, ids made unique and unknown refresh values turn refresh off", .spec("DSH-01"))
func dashboardFileNormalizes() throws {
    let json = #"""
        { "format": "tallhorn.dashboard", "version": 1, "title": "x", "refresh": 7,
          "widgets": [
            { "id": "a", "title": "t", "type": "text", "text": "hi", "width": 9, "height": "huge" },
            { "id": "a", "title": "u", "type": "table", "width": 0,
              "source": { "connection": "c", "database": "d", "query": "{}", "limit": 999999 } } ] }
        """#
    let dashboard = try DashboardFile.decode(Data(json.utf8))
    #expect(dashboard.refresh == .off)
    #expect(dashboard.widgets.map(\.width) == [4, 1])
    #expect(dashboard.widgets[0].height == .medium)
    #expect(dashboard.widgets[0].id != dashboard.widgets[1].id)
    #expect(dashboard.widgets[1].source?.limit == DataSource.maxLimit)
    #expect(dashboard.aliases == ["c"])
}

@Test("file names come from titles, stay safe and don't collide", .spec("DSH-01"))
func dashboardNaming() {
    #expect(DashboardFile.fileStem(for: "Orders / Q3: revenue!") == "Orders  Q3 revenue")
    #expect(DashboardFile.fileStem(for: "../../etc") == "etc")
    #expect(DashboardFile.fileStem(for: "///") == "Dashboard")
    #expect(DashboardNaming.uniqueID(for: "Orders", existing: []) == "Orders")
    #expect(DashboardNaming.uniqueID(for: "Orders", existing: ["orders", "Orders 2"]) == "Orders 3")
    // A look-alike (Cyrillic е, accents, case) of an existing file gets a number, so the two never read the same.
    #expect(DashboardNaming.uniqueID(for: "R\u{0435}venue", existing: ["Revenue"]) == "R\u{0435}venue 2")
    #expect(DashboardNaming.uniqueID(for: "RÉVENUE", existing: ["Revenue"]) == "RÉVENUE 2")
    #expect(DashboardNaming.skeleton("R\u{0435}venue") == DashboardNaming.skeleton("revenue"))
    #expect(DashboardNaming.uniqueID(for: "Umsätze", existing: ["Revenue"]) == "Umsätze")
}

// MARK: - Layout and aliases (DSH-02, DSH-03)

@Test("widgets pack into rows of four columns in order", .spec("DSH-03"))
func dashboardLayout() {
    let rows = DashboardLayout.rows(sample.widgets)
    #expect(rows.map { $0.map(\.id) } == [["a1"], ["b2"], ["c3", "d4"]])
    #expect(DashboardLayout.rows([]).isEmpty)
}

@Test("aliases resolve to the chosen connection, else a unique name match", .spec("DSH-02"))
func dashboardBindings() {
    let prod = UUID()
    let other = UUID()
    let available = [(id: prod, name: "Orders-Prod"), (id: other, name: "Staging")]
    #expect(DashboardBindings().resolve("orders-prod", among: available) == prod)
    #expect(DashboardBindings().resolve("unknown", among: available) == nil)
    #expect(DashboardBindings(["unknown": other]).resolve("unknown", among: available) == other)
    // A binding to a deleted connection falls back to matching names.
    #expect(DashboardBindings(["orders-prod": UUID()]).resolve("orders-prod", among: available) == prod)
    let twins = [(id: prod, name: "Local"), (id: other, name: "local")]
    #expect(DashboardBindings().resolve("local", among: twins) == nil)
}

// MARK: - Data (DSH-03)

@Test("charts plot grouped rows, count rows without a value field, and skip what they can't plot", .spec("DSH-03"))
func dashboardChartData() {
    let grouped: [BSONDocument] = [
        ["_id": "paid", "n": .int64(9_007_199_254_740_993)], ["_id": "new", "n": 3], ["_id": "odd", "n": "x"],
        ["n": 1],
    ]
    let chart = DashboardData.chart(grouped, spec: ChartSpec(mark: .bar, x: "_id", y: "n"))
    #expect(chart.kind == .text)
    #expect(chart.points.map(\.label) == ["paid", "new"])
    #expect(chart.skipped == 2)
    #expect(!chart.hasSeries)

    let rows: [BSONDocument] = [
        ["s": "a", "c": "x"], ["s": "a", "c": "y"], ["s": "b", "c": "x"], ["s": "a", "c": "x"],
    ]
    let counted = DashboardData.chart(rows, spec: ChartSpec(mark: .bar, x: "s", series: "c"))
    #expect(counted.points.map { "\($0.label)/\($0.series ?? "")=\(Int($0.y))" } == ["a/x=2", "a/y=1", "b/x=1"])
    #expect(counted.hasSeries)
    // Pie charts have no series.
    #expect(!DashboardData.chart(rows, spec: ChartSpec(mark: .pie, x: "s", series: "c")).hasSeries)

    let times: [BSONDocument] = [["t": .date(1_800_000_000_000), "v": 1.5], ["t": .date(1_800_000_060_000), "v": 2]]
    let line = DashboardData.chart(times, spec: ChartSpec(mark: .line, x: "t", y: "v"))
    #expect(line.kind == .date && line.points.first?.date == Date(timeIntervalSince1970: 1_800_000_000))
    let numbers: [BSONDocument] = [["x": 1, "y": .decimal128(Decimal128("2.5") ?? Decimal128(low: 0, high: 0))]]
    let scatter = DashboardData.chart(numbers, spec: ChartSpec(mark: .point, x: "x", y: "y"))
    #expect(scatter.kind == .number && scatter.points.first?.y == 2.5 && scatter.points.first?.number == 1)
    // Untrusted labels are sanitized like grid cells.
    let spoof: [BSONDocument] = [["x": "a\u{202E}b"]]
    #expect(DashboardData.chart(spoof, spec: ChartSpec(mark: .bar, x: "x")).points.first?.label == "a‹U+202E›b")

    let many = (0..<(ChartData.maxPoints + 5)).map { ["x": BSONValue.int32(Int32($0)), "y": 1] as BSONDocument }
    let capped = DashboardData.chart(many, spec: ChartSpec(mark: .line, x: "x", y: "y"))
    #expect(capped.points.count == ChartData.maxPoints && capped.truncated)
}

private let us = Locale(identifier: "en_US")

@Test("metrics show counts and fields exactly; tables keep only the chosen columns", .spec("DSH-03"))
func dashboardMetricAndTable() {
    #expect(
        DashboardData.metric(.count(1_234), spec: MetricSpec(unit: "orders"), locale: us)
            == MetricValue(text: "1,234", unit: "orders"))
    let big: [BSONDocument] = [["name": "x", "n": .int64(9_007_199_254_740_993)]]
    #expect(
        DashboardData.metric(.documents(big, hasMore: false), spec: MetricSpec(), locale: us)?.text
            == "9,007,199,254,740,993")
    #expect(DashboardData.metric(.documents(big, hasMore: false), spec: MetricSpec(field: "name"))?.text == "x")
    #expect(DashboardData.metric(.documents([], hasMore: false), spec: MetricSpec()) == nil)
    #expect(DashboardData.metric(.values(["a"], hasMore: false), spec: MetricSpec())?.text == "a")
    let decimal: [BSONDocument] = [["v": .decimal128(Decimal128("0.1000") ?? Decimal128(low: 0, high: 0))]]
    #expect(DashboardData.metric(.documents(decimal, hasMore: false), spec: MetricSpec())?.text == "0.1000")

    let rows: [BSONDocument] = [["_id": 1, "a": ["b": 2], "c": 3], ["_id": 2]]
    let table = DashboardData.table(rows, columns: ["a.b", "_id"])
    #expect(table.first?.map(\.key) == ["a.b", "_id"] && table.first?["a.b"] == 2)
    #expect(table.last?.map(\.key) == ["_id"])
    #expect(DashboardData.table(rows, columns: []) == rows)
    #expect(DashboardData.rows(.values([1, 2], hasMore: false)).map { $0["value"] } == [1, 2])
    #expect(DashboardData.rows(.count(4)).first?["count"] == .int64(4))
    #expect(DashboardData.rows(.documents(rows, hasMore: true)) == rows)
}

@Test("the in-memory store lists by title, creates unique ids and deletes", .spec("DSH-01"))
func inMemoryDashboards() async throws {
    let store = InMemoryDashboards()
    let first = try await store.create(Dashboard(title: "Orders"))
    let second = try await store.create(Dashboard(title: "orders"))
    #expect(first == "Orders" && second == "orders 2")
    try await store.save(Dashboard(title: "A"), id: second)
    #expect(try await store.list().map(\.title) == ["A", "Orders"])
    #expect(try await store.load(first).title == "Orders")
    try await store.delete(first)
    await #expect(throws: (any Error).self) { try await store.load(first) }
}

@Test("damaged files say where the problem is", .spec("DSH-01"))
func dashboardFileMessages() {
    func message(_ json: String) -> String? {
        do {
            _ = try DashboardFile.decode(Data(json.utf8))
            return nil
        } catch {
            return error.message
        }
    }
    let header = #""format": "tallhorn.dashboard", "version": 1, "title": "x""#
    #expect(
        message(
            "{ \(header), \"widgets\": [{ \"id\": \"a\", \"title\": \"t\", \"type\": \"text\", \"width\": \"wide\" }] }"
        )?.contains("widgets[0].width") == true)
    #expect(message("{ \(header), \"widgets\": [{ \"title\": \"t\", \"type\": \"text\" }] }")?.contains("“id”") == true)
    let many = (0...Dashboard.maxWidgets).map { #"{ "id": "w\#($0)", "title": "t", "type": "text" }"# }.joined(
        separator: ",")
    #expect(message("{ \(header), \"widgets\": [\(many)] }")?.contains("at most") == true)
}
// MARK: - Untrusted builds in shared files (DSH-05, DSH-08)

/// A file with one table widget whose `build` is `build` (JSON).
private func file(build: String) -> Data {
    Data(
        #"""
        { "format": "tallhorn.dashboard", "version": 1, "title": "x", "widgets": [{ "id": "a", "title": "t",
          "type": "table", "source": { "connection": "c", "database": "d", "collection": "o", "query": "",
          "build": \#(build) } }] }
        """#.utf8)
}

@Test(
    "a shared file's array index, bin size and date range are clamped, and its pipeline builds without trapping",
    .spec("DSH-01", "DSH-08"))
func dashboardFileClampsBuilds() throws {
    func chart(_ build: String) throws -> ChartQuery {
        try #require(try DashboardFile.decode(file(build: build)).widgets.first?.source?.chart)
    }
    let index = try chart(#"{ "dimension": { "field": "tags", "array": "element", "index": 3000000000 } }"#)
    #expect(index.dimension?.array == .element(Int(Int32.max)))
    let below = try chart(#"{ "dimension": { "field": "tags", "array": "element", "index": -3000000000 } }"#)
    #expect(below.dimension?.array == .element(Int(Int32.min)))
    let size = try chart(#"{ "dimension": { "field": "n", "binning": "number", "size": 1e19 } }"#)
    #expect(size.dimension?.binning == .number(ChartBinning.maxBinSize))
    let days = try chart(
        #"{ "dimension": { "field": "s" }, "filters": [{ "field": "t", "type": "last", "amount": 1e15, "unit": "day" }] }"#
    )
    #expect(days.filters.first?.condition == .last(ChartFilter.maxAmount, .day))
    let years = try chart(
        #"{ "dimension": { "field": "s" }, "filters": [{ "field": "t", "type": "last", "amount": 1000000000, "unit": "year" }] }"#
    )
    #expect(years.filters.first?.condition == .last(ChartFilter.maxAmount, .year))
    for query in [index, below, size, days, years] {
        _ = try ChartPipeline.build(query, limit: DataSource.maxLimit)
    }
    // Agents send the same object.
    let agent = try DashboardFile.decodeBuild(
        Data(#"{ "dimension": { "field": "tags", "array": "element", "index": 3000000000 } }"#.utf8))
    #expect(agent.dimension?.array == .element(Int(Int32.max)))
}

@Test("a NUL in a shared file's field names or labels refuses the file with a message", .spec("DSH-01", "DSH-08"))
func dashboardFileRefusesNULNames() {
    let builds = [
        #"{ "fields": ["a\u0000"] }"#,
        #"{ "dimension": { "field": "a\u0000" } }"#,
        #"{ "series": { "field": "a\u0000" }, "dimension": { "field": "b" } }"#,
        #"{ "dimension": { "field": "b" }, "measures": [{ "aggregate": "sum", "field": "a\u0000" }] }"#,
        #"{ "dimension": { "field": "b" }, "measures": [{ "aggregate": "count", "label": "a\u0000" }] }"#,
        #"{ "dimension": { "field": "b" }, "filters": [{ "field": "a\u0000", "type": "exists" }] }"#,
    ]
    for build in builds {
        do {
            _ = try DashboardFile.decode(file(build: build))
            Issue.record("accepted \(build)")
        } catch {
            #expect(error.code == .invalid && error.message == "Widget 1 has a field name that isn't valid.")
        }
    }
}

@Test(
    "a save checks the dashboard is still at the revision it was read at, so changes made elsewhere aren't overwritten",
    .spec("DSH-01"))
func inMemoryDashboardsRevisions() async throws {
    let store = InMemoryDashboards(["ops": Dashboard(title: "Ops")])
    let (dashboard, revision) = try await store.read("ops")
    #expect(dashboard.title == "Ops" && revision == DashboardRevision(DashboardFile.encode(dashboard)))

    // Someone else changes it (a git pull): a save over the old revision is refused and writes nothing.
    try await store.save(Dashboard(title: "Theirs"), id: "ops")
    await #expect(throws: DashboardFileChanged.self) {
        _ = try await store.save(Dashboard(title: "Mine"), id: "ops", replacing: revision)
    }
    #expect(try await store.load("ops").title == "Theirs")
    #expect(DashboardFileChanged().localizedDescription == "The file changed outside Tallhorn.")

    // Over the current revision it saves, and returns the new one.
    let current = try await store.read("ops").revision
    let saved = try await store.save(Dashboard(title: "Mine"), id: "ops", replacing: current)
    #expect(saved == DashboardRevision(DashboardFile.encode(Dashboard(title: "Mine"))))
    #expect(try await store.load("ops").title == "Mine")
    // A dashboard that's gone has no revision to match.
    try await store.delete("ops")
    await #expect(throws: DashboardFileChanged.self) {
        _ = try await store.save(Dashboard(title: "Mine"), id: "ops", replacing: saved)
    }
}
