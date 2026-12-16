import BSONCore
import BisonDomain
import BisonFeatures
import BisonTestSupport
import Foundation
import SuiteCore
import SuiteTestSupport
import Synchronization
import Testing

private let en = Locale(identifier: "en_US")
nonisolated private let refused = Problem(title: "Not allowed", message: "no", details: "code 13")

nonisolated private func stats(_ count: Int64, size: Int64, indexSize: Int64 = 4_096, shards: Int = 1)
    -> CollectionStats
{
    CollectionStats(
        count: count, dataSize: size, storageSize: size / 2, freeStorageSize: 0, indexCount: 1, indexSize: indexSize,
        shards: shards)
}

private func names(_ count: Int) -> [CollectionInfo] { (0..<count).map { CollectionInfo(name: "c\($0)") } }

@Test("collections list first, then every collection's statistics, at most four at a time", .spec("UI-08"))
func loadsStatsWithBoundedConcurrency() async throws {
    let client = try await ScriptedStatsClient(collections: .success(names(12))) { name in
        stats(Int64(name.dropFirst())!, size: 1_000)
    }
    let model = DatabaseOverviewModel(database: "shop", client: client)
    #expect(model.collections.value == nil && model.summary().isEmpty)
    await model.load()
    #expect(model.pendingCount == 0)
    #expect(model.collections.value?.count == 12)
    #expect(model.visibleRows.first?.documentCount == 0)
    #expect(client.peak <= 4 && client.peak >= 1)
    #expect(Set(client.calls).count == 12)

    #expect(model.summary(locale: en).hasPrefix("12 collections · 66 documents"))
    // Loading again asks for nothing more.
    await model.load()
    #expect(client.calls.count == 12)
}

@Test("views get no statistics request and show as not applicable", .spec("UI-08"))
func viewsAreSkipped() async throws {
    let client = try await ScriptedStatsClient(
        collections: .success([CollectionInfo(name: "orders"), CollectionInfo(name: "paid", kind: .view)])
    ) { _ in stats(3, size: 300) }
    let model = DatabaseOverviewModel(database: "shop", client: client)
    await model.load()
    #expect(client.calls == ["orders"])
    #expect(model.collections.value?.last?.stats == .notApplicable)
    #expect(model.summary(locale: en).hasPrefix("1 collection · 1 view · 3 documents"))
}

@Test("a refusal stops further requests and explains itself once", .spec("UI-08"))
func refusalStops() async throws {
    let client = try await ScriptedStatsClient(collections: .success(names(20))) { _ in throw StatsNotAllowed(refused) }
    let model = DatabaseOverviewModel(database: "shop", client: client, concurrency: 1)
    await model.load()
    #expect(model.statsProblem == refused)
    #expect(client.calls.count == 1)
    #expect(model.collections.value?.allSatisfy { $0.stats == .notApplicable } == true)
    // The list still shows, and later loads don't retry.
    await model.load()
    #expect(client.calls.count == 1)
}

@Test("a refused dbStats also stops the collection requests", .spec("UI-08"))
func refusedTotals() async throws {
    let client = try await ScriptedStatsClient(
        collections: .success(names(3)), totals: { _ in throw StatsNotAllowed(refused) },
        script: { _ in
            try await Task.sleep(for: .seconds(30))
            return stats(1, size: 1)
        })
    let model = DatabaseOverviewModel(database: "shop", client: client, concurrency: 1)
    await model.load()
    #expect(model.statsProblem == refused)
    #expect(model.pendingCount == 0)
}

@Test("one collection's failure stays on its row; the rest load", .spec("UI-08"))
func perRowFailure() async throws {
    let timeout = Problem(title: "The query took too long", message: "stopped")
    let client = try await ScriptedStatsClient(collections: .success(names(3))) { name in
        if name == "c1" { throw timeout }
        return stats(1, size: 10)
    }
    let model = DatabaseOverviewModel(database: "shop", client: client)
    await model.load()
    let rows = try #require(model.collections.value)
    #expect(rows[1].stats == .failed(timeout))
    #expect(rows[0].loaded != nil && rows[2].loaded != nil)
    #expect(model.statsProblem == nil)
    // Sizes add up only once every collection answered; one failed, so the header leaves them out.
    #expect(model.summary(locale: en) == "3 collections")
}

@Test("a failed list becomes a Problem; refresh tries again", .spec("UI-08"))
func listFailure() async throws {
    let problem = Problem(title: "Can't reach h", message: "down")
    let client = try await ScriptedStatsClient(collections: .failure(problem)) { _ in stats(1, size: 1) }
    let model = DatabaseOverviewModel(database: "shop", client: client)
    await model.load()
    #expect(model.collections.problem == problem)
    #expect(model.visibleRows.isEmpty && model.summary().isEmpty)
    model.refresh()
    #expect(model.collections.value == nil && model.collections.problem == nil && model.loadGeneration == 1)
    await model.load()
    #expect(model.collections.problem == problem)
}

/// Requests that wait until the test opens the gate (shared by the overview tests).
nonisolated final class RequestGate: Sendable {
    private let state = Mutex<(isOpen: Bool, waiting: [CheckedContinuation<Void, Never>])>((false, []))

    var waitingCount: Int { state.withLock { $0.waiting.count } }

    func wait() async {
        await withCheckedContinuation { continuation in
            let isOpen = state.withLock { state in
                if !state.isOpen { state.waiting.append(continuation) }
                return state.isOpen
            }
            if isOpen { continuation.resume() }
        }
    }

    func open() {
        let waiting = state.withLock { state in
            state.isOpen = true
            defer { state.waiting = [] }
            return state.waiting
        }
        for continuation in waiting { continuation.resume() }
    }
}

@Test("Refresh starts over: answers to the load it replaced never land in the new list", .spec("UI-08"))
func refreshReplacesLoad() async throws {
    let gate = RequestGate()
    let answer = Mutex<Int64>(1)
    let client = try await ScriptedStatsClient(collections: .success(names(3))) { _ in
        let value = answer.withLock { $0 }
        if value == 1 { await gate.wait() }
        return stats(value, size: 10)
    }
    let model = DatabaseOverviewModel(database: "shop", client: client)
    let replaced = Task { await model.load() }
    try await waitWhile { gate.waitingCount < 3 }

    answer.withLock { $0 = 9 }
    model.refresh()
    #expect(model.collections.value == nil && model.loadGeneration == 1)
    await model.load()
    gate.open()  // the replaced load's answers arrive late
    await replaced.value
    #expect(model.collections.value?.map(\.documentCount) == [9, 9, 9])
    #expect(model.pendingCount == 0)
}

@Test("rows stay in sort order as statistics arrive one at a time", .spec("UI-08"))
func rowsStaySorted() async throws {
    let counts: [String: Int64] = ["c0": 5, "c1": 50, "c2": 1, "c3": 50, "c4": 7, "c5": 0]
    let client = try await ScriptedStatsClient(collections: .success(names(6))) { name in
        stats(counts[name]!, size: counts[name]! * 10)
    }
    let model = DatabaseOverviewModel(database: "shop", client: client, concurrency: 1)
    model.sort(by: .documents, ascending: false)
    model.filterText = "c"
    await model.load()
    #expect(model.visibleRows.map(\.id) == ["c1", "c3", "c4", "c0", "c2", "c5"])
    model.filterText = "c1"
    #expect(model.visibleRows.map(\.id) == ["c1"])
    model.filterText = ""
    model.sort(by: .name, ascending: false)
    #expect(model.visibleRows.map(\.id) == ["c5", "c4", "c3", "c2", "c1", "c0"])
}

@Test("leaving the database cancels outstanding requests; returning picks up the rest", .spec("UI-08"))
func cancellationResumes() async throws {
    let gate = Mutex(true)
    let client = try await ScriptedStatsClient(collections: .success(names(6))) { _ in
        if gate.withLock({ $0 }) { try await Task.sleep(for: .seconds(60)) }
        return stats(1, size: 1)
    }
    let model = DatabaseOverviewModel(database: "shop", client: client, concurrency: 2)
    let task = Task { await model.load() }
    try await waitWhile { client.calls.count < 2 }
    task.cancel()
    await task.value
    #expect(model.pendingCount == 6)
    #expect(client.calls.count == 2)

    gate.withLock { $0 = false }
    await model.load()
    #expect(model.pendingCount == 0)
}

@Test("cancelling while listing leaves the overview ready to list again", .spec("UI-08"))
func cancelWhileListing() async throws {
    let client = try await ScriptedStatsClient(collections: .failure(CancellationError())) { _ in stats(1, size: 1) }
    let model = DatabaseOverviewModel(database: "shop", client: client)
    await model.load()
    #expect(model.collections.value == nil && model.collections.problem == nil)
}

@Test("sorting: names ascending, numbers largest first, missing numbers last", .spec("UI-08"))
func overviewSorting() async throws {
    let sizes: [String: Int64] = ["alpha": 50, "beta": 900, "gamma": 300]
    let client = try await ScriptedStatsClient(
        collections: .success([
            CollectionInfo(name: "gamma"), CollectionInfo(name: "alpha"), CollectionInfo(name: "beta"),
            CollectionInfo(name: "view", kind: .view),
        ])
    ) { name in stats(sizes[name]! / 10, size: sizes[name]!) }
    let model = DatabaseOverviewModel(database: "shop", client: client)
    await model.load()
    #expect(model.visibleRows.map(\.id) == ["alpha", "beta", "gamma", "view"])

    #expect(!DatabaseOverviewModel.Column.dataSize.sortsAscendingFirst)
    #expect(DatabaseOverviewModel.Column.name.sortsAscendingFirst)
    model.sort(by: .dataSize, ascending: false)
    #expect(model.visibleRows.map(\.id) == ["beta", "gamma", "alpha", "view"])
    model.sort(by: .dataSize, ascending: true)
    #expect(model.visibleRows.map(\.id) == ["alpha", "gamma", "beta", "view"])
    model.sort(by: .name, ascending: false)
    #expect(model.visibleRows.map(\.id) == ["view", "gamma", "beta", "alpha"])

    for column in [DatabaseOverviewModel.Column.documents, .storageSize, .averageSize, .indexes, .indexSize] {
        model.sort(by: column, ascending: false)
        #expect(model.visibleRows.last?.id == "view", "\(column)")
    }
    // Equal numbers fall back to the name.
    model.sort(by: .indexes, ascending: false)
    #expect(model.visibleRows.map(\.id) == ["alpha", "beta", "gamma", "view"])
}

@Test("sorting by properties groups collections that have them, and keeps plain ones last", .spec("UI-08"))
func sortingByProperties() async throws {
    var capped = CollectionProperties()
    capped.isCapped = true
    var validated = CollectionProperties()
    validated.hasValidator = true
    let client = try await ScriptedStatsClient(
        collections: .success([
            CollectionInfo(name: "a"), CollectionInfo(name: "b", properties: validated),
            CollectionInfo(name: "c", properties: capped), CollectionInfo(name: "d"),
        ])
    ) { _ in stats(1, size: 1) }
    let model = DatabaseOverviewModel(database: "shop", client: client)
    await model.load()
    model.sort(by: .properties, ascending: true)
    #expect(model.visibleRows.map(\.id) == ["c", "b", "a", "d"])
    model.sort(by: .properties, ascending: false)
    #expect(model.visibleRows.map(\.id) == ["b", "c", "a", "d"])
}

@Test("the filter matches names case-insensitively", .spec("UI-08"))
func overviewFiltering() async throws {
    let client = try await ScriptedStatsClient(
        collections: .success([CollectionInfo(name: "Orders"), CollectionInfo(name: "users")])
    ) { _ in stats(1, size: 1) }
    let model = DatabaseOverviewModel(database: "shop", client: client)
    await model.load()
    model.filterText = "  ord "
    #expect(model.visibleRows.map(\.id) == ["Orders"])
    model.filterText = "zzz"
    #expect(model.visibleRows.isEmpty)
}

@Test("time-series rows hide bucket counts; sharded rows get a badge", .spec("UI-08"))
func rowPresentation() async throws {
    let client = try await ScriptedStatsClient(
        collections: .success([
            CollectionInfo(name: "metrics", kind: .timeseries), CollectionInfo(name: "orders"),
        ])
    ) { name in stats(10, size: 1_000, shards: name == "orders" ? 3 : 1) }
    let model = DatabaseOverviewModel(database: "shop", client: client)
    await model.load()
    let rows = try #require(model.collections.value)
    #expect(rows[0].documentCount == nil && rows[0].averageDocumentSize == nil)
    #expect(rows[0].loaded?.dataSize == 1_000)
    #expect(rows[0].badges == [.timeseries(timeField: nil)])
    #expect(rows[1].documentCount == 10 && rows[1].averageDocumentSize == 100)
    #expect(rows[1].badges == [.sharded(shards: 3)])
}

@Test("the header prefers dbStats totals and shows the volume when known", .spec("UI-08"))
func summaryUsesTotals() async throws {
    let totals = DatabaseStats(
        collections: 2, views: 0, objects: 1_234_567, dataSize: 2_000_000, storageSize: 1_000_000, indexes: 2,
        indexSize: 500_000, filesystemUsed: 10_000_000_000, filesystemTotal: 50_000_000_000)
    let client = try await ScriptedStatsClient(
        collections: .success(names(2)), totals: { _ in totals }, script: { _ in stats(1, size: 1) })
    let model = DatabaseOverviewModel(database: "shop", client: client)
    await model.load()
    #expect(model.totals == totals)
    let summary = model.summary(locale: en)
    #expect(summary.hasPrefix("2 collections · 1.2M documents · "))
    #expect(summary.contains(ByteFormat.string(2_000_000) + " data"))
    #expect(summary.contains(ByteFormat.string(1_000_000) + " storage"))
    #expect(summary.contains(ByteFormat.string(500_000) + " indexes"))
    #expect(
        summary.hasSuffix("volume \(ByteFormat.string(10_000_000_000)) of \(ByteFormat.string(50_000_000_000)) used"))
}

@Test("without dbStats the header adds up the collections once all have answered", .spec("UI-08"))
func summaryFromRows() async throws {
    let client = try await ScriptedStatsClient(collections: .success(names(2))) { _ in stats(5, size: 1_000) }
    let model = DatabaseOverviewModel(database: "shop", client: client)
    await model.load()
    #expect(
        model.summary(locale: en)
            == "2 collections · 10 documents · \(ByteFormat.string(2_000)) data · \(ByteFormat.string(1_000)) storage · "
            + "\(ByteFormat.string(8_192)) indexes")
}

@Test("Refresh Statistics re-reads one collection; Refresh reloads everything", .spec("UI-08"))
func refreshing() async throws {
    let answers = Mutex<Int64>(1)
    let client = try await ScriptedStatsClient(
        collections: .success([CollectionInfo(name: "orders"), CollectionInfo(name: "v", kind: .view)])
    ) { _ in stats(answers.withLock { $0 }, size: 10) }
    let model = DatabaseOverviewModel(database: "shop", client: client)
    await model.load()
    answers.withLock { $0 = 7 }
    model.refreshStats(of: ["orders"])
    #expect(model.collections.value?.first?.stats == .pending && model.loadGeneration == 1)
    await model.load()
    #expect(model.collections.value?.first?.documentCount == 7)
    model.refreshStats(of: ["v", "missing"])  // views have no statistics; nothing to ask for
    #expect(model.loadGeneration == 1)
    await model.load()
    #expect(client.calls == ["orders", "orders"])

    answers.withLock { $0 = 9 }
    model.refresh()
    #expect(model.loadGeneration == 2)
    await model.load()
    #expect(model.collections.value?.first?.documentCount == 9)
    #expect(client.calls.count == 3)
}

@Test("Refresh Statistics after a refusal asks once more", .spec("UI-08"))
func refreshStatsAfterRefusal() async throws {
    let allowed = Mutex(false)
    let client = try await ScriptedStatsClient(collections: .success(names(2))) { _ in
        guard allowed.withLock({ $0 }) else { throw StatsNotAllowed(refused) }
        return stats(4, size: 40)
    }
    let model = DatabaseOverviewModel(database: "shop", client: client, concurrency: 1)
    await model.load()
    #expect(model.statsProblem == refused && model.pendingCount == 0)
    allowed.withLock { $0 = true }
    model.refreshStats(of: ["c1"])
    #expect(model.statsProblem == nil)
    await model.load()
    #expect(model.collections.value?.map(\.documentCount) == [nil, 4])
}

@Test("numbers and sizes format with a dash for unknown and a real zero for zero", .spec("UI-08"))
func overviewFormatting() {
    #expect(DatabaseOverviewModel.number(nil) == "–")
    #expect(DatabaseOverviewModel.number(1_234_567, locale: en) == "1,234,567")
    #expect(DatabaseOverviewModel.bytes(nil) == "–")
    #expect(DatabaseOverviewModel.bytes(0) == ByteFormat.string(0))
    #expect(DatabaseOverviewModel.storageHelp(nil).hasPrefix("Space allocated"))
    #expect(DatabaseOverviewModel.storageHelp(stats(1, size: 1)) == DatabaseOverviewModel.storageHelp(nil))
    let free = CollectionStats(freeStorageSize: 4_096)
    #expect(DatabaseOverviewModel.storageHelp(free).hasSuffix("\(ByteFormat.string(4_096)) of it is free for reuse."))
}

@Test("the header agrees in number: one collection, one document", .spec("UI-08"))
func summarySingular() async throws {
    let client = try await ScriptedStatsClient(collections: .success(names(1))) { _ in stats(1, size: 10) }
    let model = DatabaseOverviewModel(database: "shop", client: client)
    await model.load()
    #expect(model.summary(locale: en).hasPrefix("1 collection · 1 document · "))
}

@Test("the header's title is the collection count; everything else is the subtitle", .spec("UI-08"))
func headerTitleAndSubtitle() async throws {
    let client = try await ScriptedStatsClient(
        collections: .success([CollectionInfo(name: "orders"), CollectionInfo(name: "v", kind: .view)])
    ) { _ in stats(3, size: 300) }
    let model = DatabaseOverviewModel(database: "shop", client: client)
    #expect(model.title().isEmpty && model.subtitle().isEmpty)
    await model.load()
    #expect(model.title(locale: en) == "1 collection")
    #expect(model.subtitle(locale: en).hasPrefix("1 view · 3 documents · "))
    #expect(model.summary(locale: en) == model.title(locale: en) + " · " + model.subtitle(locale: en))
}

@Test("an empty database's header says so without a row of zeros", .spec("UI-08"))
func emptyDatabaseHeader() async throws {
    let client = try await ScriptedStatsClient(
        collections: .success([]),
        totals: { _ in DatabaseStats(objects: 0, dataSize: 0, storageSize: 0, indexSize: 0) },
        script: { _ in stats(1, size: 1) })
    let model = DatabaseOverviewModel(database: "empty", client: client)
    await model.load()
    #expect(model.title(locale: en) == "0 collections")
    #expect(model.subtitle(locale: en).isEmpty)
}

// QA F-M4-6: a collection with a TTL index had no TTL badge. QA F-M20-1: a collection sharded but still on one shard had
// no Sharded badge.
@Test("TTL indexes and sharded collections are badged, from the indexes and the cluster's catalog", .spec("UI-08"))
func ttlIndexAndShardedBadges() async throws {
    let ttlIndexes = [Int64(3_600), 60].compactMap { seconds in
        IndexInfo(
            listIndexesEntry: [
                "v": 2, "key": ["at": 1], "name": .string("at_\(seconds)"), "expireAfterSeconds": .int64(seconds),
            ])
    }
    let collections: [CollectionInfo] = [
        CollectionInfo(name: "events"), CollectionInfo(name: "items"), CollectionInfo(name: "spread"),
    ]
    func badges(_ model: DatabaseOverviewModel, _ name: String) -> [CollectionBadge] {
        model.visibleRows.first { $0.info.name == name }?.badges ?? []
    }
    let client = try await ScriptedStatsClient(
        collections: .success(collections),
        indexes: { name in name == "events" ? ttlIndexes : [] },
        sharded: .success(["items"]),
        script: { name in stats(1, size: 10, shards: name == "spread" ? 2 : 1) })
    let model = DatabaseOverviewModel(database: "shop", client: client)
    await model.load()
    #expect(badges(model, "events") == [.ttlIndex(afterSeconds: 60)])  // the shortest
    #expect(badges(model, "items") == [.sharded(shards: 1)])  // sharded, still on one shard
    #expect(badges(model, "spread").isEmpty)  // the catalog says it isn't sharded
    #expect(CollectionBadge.sharded(shards: 1).detail.contains("one shard so far"))
    // Sharded by the catalog, without statistics: nothing said about where its data is (QA review).
    #expect(CollectionBadge.sharded(shards: 0).detail == "A sharded collection.")
    #expect(CollectionBadge.ttlIndex(afterSeconds: 1).detail.contains("1 second after"))
    #expect(CollectionBadge.ttlIndex(afterSeconds: 60).detail.contains("60 seconds after"))
    #expect(CollectionBadge.ttlIndex(afterSeconds: 60).title == "TTL")

    // A catalog that can't be read leaves data on several shards as the only sign.
    let unreadable = try await ScriptedStatsClient(collections: .success(collections), sharded: .failure(refused)) {
        name in stats(1, size: 10, shards: name == "spread" ? 2 : 1)
    }
    let fallback = DatabaseOverviewModel(database: "shop", client: unreadable)
    await fallback.load()
    #expect(badges(fallback, "spread") == [.sharded(shards: 2)] && badges(fallback, "items").isEmpty)
}
