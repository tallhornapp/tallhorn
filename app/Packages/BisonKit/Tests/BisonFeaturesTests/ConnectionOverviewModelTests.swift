import BisonDomain
import BisonFeatures
import BisonTestSupport
import Foundation
import SuiteCore
import SuiteTestSupport
import Synchronization
import Testing

private let en = Locale(identifier: "en_US")
nonisolated private let refused = Problem(title: "Not allowed", message: "no")

nonisolated private func totals(_ objects: Int64, size: Int64) -> DatabaseStats {
    DatabaseStats(
        collections: 2, views: 0, objects: objects, dataSize: size, storageSize: size / 2, indexes: 3, indexSize: 4_096)
}

private func client(
    _ databases: [DatabaseInfo], stats: @escaping @Sendable (String) async throws -> DatabaseStats
) async throws -> ScriptedStatsClient {
    try await ScriptedStatsClient(collections: .success([]), databases: databases, totals: stats) { _ in
        CollectionStats()
    }
}

private func databases(_ count: Int) -> [DatabaseInfo] {
    (0..<count).map { DatabaseInfo(name: "db\($0)", sizeOnDisk: Int64($0 + 1) * 1_000) }
}

@Test("databases list first, then each database's totals, at most four at a time", .spec("UI-09"))
func connectionOverviewLoads() async throws {
    let fake = try await client(databases(10)) { name in totals(Int64(name.dropFirst(2))!, size: 100) }
    let model = ConnectionOverviewModel(client: fake)
    #expect(model.title().isEmpty && model.subtitle().isEmpty)
    await model.load()
    #expect(model.pendingCount == 0)
    #expect(fake.databasePeak <= 4 && fake.databaseCalls.count == 10)
    #expect(model.title() == "10 databases")
    #expect(model.subtitle(locale: en) == "\(ByteFormat.string(55_000)) on disk · 45 documents")
    await model.load()
    #expect(fake.databaseCalls.count == 10)
}

@Test("the header agrees in number, and leaves out totals it doesn't have", .spec("UI-09"))
func connectionOverviewSingular() async throws {
    let one = ConnectionOverviewModel(
        client: try await client([DatabaseInfo(name: "only")]) { _ in totals(1, size: 1) })
    await one.load()
    #expect(one.title() == "1 database")
    #expect(one.subtitle(locale: en) == "1 document")
    let none = ConnectionOverviewModel(client: try await client([]) { _ in totals(1, size: 1) })
    await none.load()
    #expect(none.title() == "0 databases" && none.subtitle().isEmpty)
}

@Test("a refusal stops further requests and explains itself once", .spec("UI-09"))
func connectionOverviewRefused() async throws {
    let fake = try await client(databases(8)) { _ in throw StatsNotAllowed(refused) }
    let model = ConnectionOverviewModel(client: fake, concurrency: 1)
    await model.load()
    #expect(model.statsProblem == refused)
    #expect(fake.databaseCalls.count == 1)
    #expect(model.databases.value?.allSatisfy { $0.stats == .notApplicable } == true)
    #expect(model.subtitle(locale: en) == "\(ByteFormat.string(36_000)) on disk")
    await model.load()
    #expect(fake.databaseCalls.count == 1)
}

@Test("a refused admin, config or local marks only its row; the user databases still load", .spec("UI-09"))
func connectionOverviewSystemRefusals() async throws {
    let names = ["admin", "blog", "config", "local", "shop"]
    let fake = try await client(names.map { DatabaseInfo(name: $0, sizeOnDisk: 1_000) }) { name in
        if name == "config" || name == "local" { throw StatsNotAllowed(refused) }
        return totals(name == "shop" ? 40 : 2, size: 100)
    }
    let model = ConnectionOverviewModel(client: fake, concurrency: 1)
    await model.load()
    #expect(model.statsProblem == nil)
    #expect(fake.databaseCalls == names)
    let rows = try #require(model.databases.value)
    #expect(rows.map { $0.loaded != nil } == [true, true, false, false, true])
    #expect(rows[2].stats == .notApplicable && rows[3].stats == .notApplicable)
    // Every database answered, refusals included: the total counts what this user may read.
    #expect(model.subtitle(locale: en) == "\(ByteFormat.string(5_000)) on disk · 44 documents")

    // A user database's refusal still stops statistics for the rest.
    let stopped = ConnectionOverviewModel(
        client: try await client(names.map { DatabaseInfo(name: $0) }) { name in
            if name != "admin" { throw StatsNotAllowed(refused) }
            return totals(1, size: 1)
        }, concurrency: 1)
    await stopped.load()
    #expect(stopped.statsProblem == refused)
    #expect(
        stopped.databases.value?.map(\.stats) == [
            .loaded(totals(1, size: 1)), .notApplicable, .notApplicable, .notApplicable, .notApplicable,
        ])
    #expect(!stopped.subtitle(locale: en).contains("document"))
}

@Test("Refresh starts over: answers to the load it replaced never land in the new list", .spec("UI-09"))
func connectionOverviewRefreshReplacesLoad() async throws {
    let gate = RequestGate()
    let answer = Mutex<Int64>(1)
    let fake = try await client(databases(2)) { _ in
        let value = answer.withLock { $0 }
        if value == 1 { await gate.wait() }
        return totals(value, size: 1)
    }
    let model = ConnectionOverviewModel(client: fake)
    let replaced = Task { await model.load() }
    try await waitWhile { gate.waitingCount < 2 }

    answer.withLock { $0 = 7 }
    model.refresh()
    await model.load()
    gate.open()  // the replaced load's answers arrive late
    await replaced.value
    #expect(model.databases.value?.map { $0.loaded?.objects } == [7, 7])
    #expect(model.loadGeneration == 1)
}

@Test("rows stay in sort order as totals arrive one at a time", .spec("UI-09"))
func connectionOverviewRowsStaySorted() async throws {
    let objects: [String: Int64] = ["db0": 3, "db1": 30, "db2": 300, "db3": 30]
    let fake = try await client(databases(4)) { name in totals(objects[name]!, size: 1) }
    let model = ConnectionOverviewModel(client: fake, concurrency: 1)
    model.sort(by: .documents, ascending: false)
    await model.load()
    #expect(model.visibleRows.map(\.id) == ["db2", "db1", "db3", "db0"])
}

@Test("a refusal cancels the requests still running", .spec("UI-09"))
func connectionOverviewRefusalCancels() async throws {
    let fake = try await client(databases(3)) { name in
        if name == "db0" { throw StatsNotAllowed(refused) }
        try await Task.sleep(for: .seconds(30))
        return totals(1, size: 1)
    }
    let model = ConnectionOverviewModel(client: fake)
    await model.load()
    #expect(model.pendingCount == 0 && model.statsProblem == refused)
}

@Test("one database's failure stays on its row", .spec("UI-09"))
func connectionOverviewRowFailure() async throws {
    let timeout = Problem(title: "The query took too long", message: "stopped")
    let fake = try await client(databases(3)) { name in
        if name == "db1" { throw timeout }
        return totals(1, size: 1)
    }
    let model = ConnectionOverviewModel(client: fake)
    await model.load()
    #expect(model.databases.value?[1].stats == .failed(timeout))
    #expect(model.databases.value?[0].loaded != nil)
    // Not every database answered, so no document total.
    #expect(!model.subtitle(locale: en).contains("documents"))
}

@Test("a failed list becomes a Problem; a cancelled one can list again", .spec("UI-09"))
func connectionOverviewListFailure() async throws {
    let problem = Problem(title: "Can't reach h", message: "down")
    let failing = ConnectionOverviewModel(
        client: try await ScriptedStatsClient(collections: .failure(problem)) { _ in CollectionStats() })
    await failing.load()
    #expect(failing.databases.problem == problem)
    failing.refresh()
    #expect(failing.databases.value == nil && failing.databases.problem == nil && failing.loadGeneration == 1)
    await failing.load()
    #expect(failing.databases.problem == problem)

    let cancelled = ConnectionOverviewModel(
        client: try await ScriptedStatsClient(collections: .failure(CancellationError())) { _ in CollectionStats() })
    await cancelled.load()
    #expect(cancelled.databases.value == nil && cancelled.databases.problem == nil)
}

@Test("leaving cancels outstanding requests; returning picks up the rest", .spec("UI-09"))
func connectionOverviewResumes() async throws {
    let gate = Mutex(true)
    let fake = try await client(databases(5)) { _ in
        if gate.withLock({ $0 }) { try await Task.sleep(for: .seconds(60)) }
        return totals(1, size: 1)
    }
    let model = ConnectionOverviewModel(client: fake, concurrency: 2)
    let task = Task { await model.load() }
    try await waitWhile { fake.databaseCalls.count < 2 }
    task.cancel()
    await task.value
    #expect(model.pendingCount == 5)
    gate.withLock { $0 = false }
    await model.load()
    #expect(model.pendingCount == 0)
}

@Test("sorting: names ascending, numbers largest first, missing last; filtering by name", .spec("UI-09"))
func connectionOverviewSorting() async throws {
    let fake = try await client([
        DatabaseInfo(name: "shop", sizeOnDisk: 9_000), DatabaseInfo(name: "admin", sizeOnDisk: 100),
        DatabaseInfo(name: "blog", sizeOnDisk: 5_000), DatabaseInfo(name: "empty"),
    ]) { name in
        if name == "empty" { throw Problem(title: "x", message: "y") }
        return totals(name == "shop" ? 50 : 5, size: name == "blog" ? 900 : 10)
    }
    let model = ConnectionOverviewModel(client: fake)
    await model.load()
    #expect(model.visibleRows.map(\.id) == ["admin", "blog", "empty", "shop"])
    #expect(model.visibleRows.first?.isSystem == true && model.visibleRows[1].isSystem == false)
    #expect(ConnectionOverviewModel.Column.name.sortsAscendingFirst)
    #expect(!ConnectionOverviewModel.Column.sizeOnDisk.sortsAscendingFirst)

    model.sort(by: .sizeOnDisk, ascending: false)
    #expect(model.visibleRows.map(\.id) == ["shop", "blog", "admin", "empty"])
    model.sort(by: .sizeOnDisk, ascending: true)
    #expect(model.visibleRows.map(\.id) == ["admin", "blog", "shop", "empty"])
    model.sort(by: .documents, ascending: false)
    #expect(model.visibleRows.map(\.id) == ["shop", "admin", "blog", "empty"])
    model.sort(by: .dataSize, ascending: false)
    #expect(model.visibleRows.first?.id == "blog")
    for column in [ConnectionOverviewModel.Column.collections, .storageSize, .indexes, .indexSize] {
        model.sort(by: column, ascending: false)
        #expect(model.visibleRows.last?.id == "empty", "\(column)")
    }
    model.sort(by: .name, ascending: false)
    #expect(model.visibleRows.map(\.id) == ["shop", "empty", "blog", "admin"])

    model.filterText = " SH "
    #expect(model.visibleRows.map(\.id) == ["shop"])
}

// QA F-M4-11: the Collections column was dbStats' count (system.views and time-series buckets in, views out): 4 where
// the database's own overview said "3 collections · 1 view".
@Test(
    "the Collections column counts as the database overview does; dbStats' count only when listing fails",
    .spec("UI-09"))
func connectionOverviewCollectionCounts() async throws {
    let listed = [
        CollectionInfo(name: "users"), CollectionInfo(name: "orders"),
        CollectionInfo(name: "metrics", kind: .timeseries),
        CollectionInfo(name: "paid_orders", kind: .view),
    ]
    let fake = try await ScriptedStatsClient(
        collections: .success(listed), databases: [DatabaseInfo(name: "qa_shop", sizeOnDisk: 1)],
        totals: { _ in totals(10, size: 100) }, script: { _ in CollectionStats() })
    let model = ConnectionOverviewModel(client: fake)
    await model.load()
    let row = try #require(model.visibleRows.first)
    #expect(row.collectionCount == 3 && row.listedViews == 1)

    let unlisted = try await ScriptedStatsClient(
        collections: .failure(refused), databases: [DatabaseInfo(name: "qa_shop", sizeOnDisk: 1)],
        totals: { _ in totals(10, size: 100) }, script: { _ in CollectionStats() })
    let fallback = ConnectionOverviewModel(client: unlisted)
    await fallback.load()
    #expect(fallback.visibleRows.first?.collectionCount == 2 && fallback.visibleRows.first?.listedViews == nil)
}
