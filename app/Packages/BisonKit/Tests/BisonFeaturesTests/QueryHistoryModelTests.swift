import BisonDomain
import BisonFeatures
import BisonTestSupport
import Foundation
import SuiteCore
import SuiteTestSupport
import Synchronization
import Testing

private let connection = UUID()
private let users = MongoNamespace(database: "app", collection: "users")

private func entry(_ filter: String, at seconds: Double, pinned: Bool = false) -> QueryHistoryEntry {
    QueryHistoryEntry(
        connectionID: connection, namespace: users, kind: .find, filter: filter,
        executedAt: Date(timeIntervalSince1970: seconds), isPinned: pinned)
}

private func seeded() -> InMemoryQueryHistory {
    InMemoryQueryHistory([
        entry("{age: 1}", at: 1), entry("{name: 'ada'}", at: 2), entry("{agent: true}", at: 3, pinned: true),
    ])
}

private func makeModel(_ store: any QueryHistoryStore, clock: TestClock = TestClock()) -> QueryHistoryModel {
    QueryHistoryModel(connectionID: connection, namespace: users, store: store, clock: clock)
}

private func filters(_ model: QueryHistoryModel) -> [String]? { model.entries.value?.map(\.filter) }

@Test("loads pinned first, then newest, once", .spec("QRY-04"))
func loadsOnce() async {
    let store = seeded()
    let model = makeModel(store)
    #expect(model.entries == .idle)
    await model.loadIfNeeded()
    await model.loadIfNeeded()
    #expect(filters(model) == ["{agent: true}", "{name: 'ada'}", "{age: 1}"])
    #expect(store.calls == ["entries"])
}

@Test("typing searches once after the pause, not per keystroke", .spec("QRY-04"))
func searchIsDebounced() async {
    let store = seeded()
    let clock = TestClock()
    let model = makeModel(store, clock: clock)
    await model.loadIfNeeded()

    for text in ["a", "ag", "age"] {
        model.searchText = text
        await clock.waitForSleepers()
    }
    model.searchText = "age"  // unchanged: no new search
    clock.advance(by: QueryHistoryModel.defaultDebounce - .milliseconds(1))
    #expect(store.calls == ["entries"])
    #expect(clock.pendingSleepCount == 1)

    clock.advance(by: .milliseconds(1))
    await model.waitForPendingSearch()
    #expect(store.calls == ["entries", "entries"])
    #expect(filters(model) == ["{agent: true}", "{age: 1}"])
    #expect(!model.hasNoSearchResults)

    model.searchText = "zebra"
    await clock.waitForSleepers()
    clock.advance(by: QueryHistoryModel.defaultDebounce)
    await model.waitForPendingSearch()
    #expect(filters(model) == [])
    #expect(model.hasNoSearchResults)
}

@Test("an explicit reload supersedes a pending search", .spec("QRY-04"))
func reloadCancelsPendingSearch() async {
    let store = seeded()
    let clock = TestClock()
    let model = makeModel(store, clock: clock)
    model.searchText = "name"
    await clock.waitForSleepers()
    await model.reload()
    await model.waitForPendingSearch()
    #expect(clock.pendingSleepCount == 0)
    #expect(store.calls == ["entries"])
    #expect(filters(model) == ["{name: 'ada'}"])
}

@Test("pin, unpin, delete and clear update the list", .spec("QRY-04"))
func pinDeleteClear() async throws {
    let store = seeded()
    let model = makeModel(store)
    await model.loadIfNeeded()
    let age = try #require(model.entries.value?.last)

    await model.togglePinned(age.id)
    #expect(filters(model) == ["{agent: true}", "{age: 1}", "{name: 'ada'}"])
    await model.setPinned(false, for: age.id)
    #expect(filters(model) == ["{agent: true}", "{name: 'ada'}", "{age: 1}"])
    await model.togglePinned(UUID())  // not in the list: nothing happens
    #expect(store.calls.filter { $0 == "setPinned" }.count == 2)

    model.selection = age.id
    await model.delete(age.id)
    #expect(model.selection == nil)
    #expect(filters(model) == ["{agent: true}", "{name: 'ada'}"])

    await model.clear()
    #expect(filters(model) == ["{agent: true}"])
    #expect(model.actionProblem == nil)
}

@Test("recording a run adds it to the top", .spec("QRY-04"))
func recordingRefreshes() async {
    let model = makeModel(seeded())
    await model.record(entry("{fresh: 1}", at: 10))
    #expect(filters(model)?.prefix(2) == ["{agent: true}", "{fresh: 1}"])
}

@Test("re-run exposes the chosen or selected entry until handled", .spec("QRY-04"))
func rerunExposesEntry() async throws {
    let model = makeModel(seeded())
    await model.loadIfNeeded()
    model.rerun()
    #expect(model.rerunRequest == nil)
    #expect(model.selectedEntry == nil)

    let ada = try #require(model.entries.value?[1])
    model.selection = ada.id
    #expect(model.selectedEntry == ada)
    model.rerun()
    #expect(model.rerunRequest == ada)
    model.didHandleRerun()
    #expect(model.rerunRequest == nil)

    let pinned = try #require(model.entries.value?.first)
    model.rerun(pinned.id)
    #expect(model.rerunRequest == pinned)
    model.rerun(UUID())
    #expect(model.rerunRequest == pinned)
}

@Test("load and action failures are reported without losing the list", .spec("QRY-04"))
func failures() async throws {
    let store = seeded()
    let model = makeModel(store)
    store.setFailing(true)
    await model.loadIfNeeded()
    #expect(model.entries.problem != nil)

    store.setFailing(false)
    await model.reload()
    let first = try #require(model.entries.value?.first)
    store.setFailing(true)
    await model.delete(first.id)
    #expect(model.actionProblem != nil)
    store.setFailing(false)
    await model.setPinned(false, for: first.id)
    #expect(model.actionProblem == nil)
    #expect(filters(model) == ["{agent: true}", "{name: 'ada'}", "{age: 1}"])
    #expect(model.entries.value?.contains(where: \.isPinned) == false)
}

/// Holds `entries` calls for the search text "slow" until the test releases them.
nonisolated private final class GatedQueryHistory: QueryHistoryStore {
    let inner: InMemoryQueryHistory
    private let waiting = Mutex<CheckedContinuation<Void, Never>?>(nil)
    private let failSlow: Bool

    init(_ inner: InMemoryQueryHistory, failSlow: Bool) {
        self.inner = inner
        self.failSlow = failSlow
    }

    var hasWaiter: Bool { waiting.withLock { $0 != nil } }

    func release() { waiting.withLock { $0.take() }?.resume() }

    func record(_ entry: QueryHistoryEntry) async throws -> QueryHistoryEntry { try await inner.record(entry) }
    func setPinned(_ isPinned: Bool, id: UUID) async throws { try await inner.setPinned(isPinned, id: id) }
    func delete(_ id: UUID) async throws { try await inner.delete(id) }
    func clear(connection: UUID, namespace: MongoNamespace?, includingPinned: Bool) async throws {
        try await inner.clear(connection: connection, namespace: namespace, includingPinned: includingPinned)
    }

    func entries(connection: UUID, namespace: MongoNamespace, search: String, limit: Int) async throws
        -> [QueryHistoryEntry]
    {
        if search == "slow" {
            await withCheckedContinuation { continuation in waiting.withLock { $0 = continuation } }
            if failSlow { throw FakeError("slow") }
            return []
        }
        return try await inner.entries(connection: connection, namespace: namespace, search: search, limit: limit)
    }
}

@Test("a slow earlier load never overwrites a newer one", .spec("QRY-04"), arguments: [false, true])
func staleLoadsAreDropped(failSlow: Bool) async throws {
    let store = GatedQueryHistory(seeded(), failSlow: failSlow)
    let model = makeModel(store)
    model.searchText = "slow"
    let slow = Task { await model.reload() }
    try await waitWhile { !store.hasWaiter }
    #expect(model.entries.isLoading)

    model.searchText = ""
    await model.reload()
    store.release()
    await slow.value
    #expect(filters(model)?.count == 3)
}

// QA F-M6-4: ↓ in the search field didn't move into the list.
@Test("↓ from the search field selects the first entry, keeping one already selected", .spec("QRY-04"))
func downArrowSelectsFirst() async {
    let model = makeModel(seeded())
    #expect(!model.selectFirstIfNone())  // nothing listed yet
    await model.loadIfNeeded()
    #expect(model.selectFirstIfNone() && model.selection == model.entries.value?.first?.id)
    let second = model.entries.value?[1].id
    model.selection = second
    model.selectFirstIfNone()
    #expect(model.selection == second)
}
