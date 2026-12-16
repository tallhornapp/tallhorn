import BisonDomain
import Foundation
import Observation
import SuiteCore

/// State and intents of a collection's query history panel (QRY-04): list, search, pin, delete, re-run.
///
/// Typing in the search field reloads after a short pause (`debounce`), so a burst of keystrokes costs one
/// query. Only the latest load may update `entries`; earlier, slower ones are dropped.
@Observable
public final class QueryHistoryModel {
    public let connectionID: UUID
    public let namespace: MongoNamespace
    /// Pinned first, then newest first. Stays `.loaded` with the previous list while a new search runs.
    public private(set) var entries: Loadable<[QueryHistoryEntry]> = .idle
    /// Free text; every word must match the start of a word in the query text.
    public var searchText = "" {
        didSet { if searchText != oldValue { scheduleSearch() } }
    }
    public var selection: QueryHistoryEntry.ID?

    /// ↓ from the search field (QA F-M6-4): the list takes focus with its first entry selected, unless one already is.
    /// Returns whether there's a list to move into.
    @discardableResult
    public func selectFirstIfNone() -> Bool {
        guard let first = entries.value?.first else { return false }
        if selection == nil || !(entries.value ?? []).contains(where: { $0.id == selection }) { selection = first.id }
        return true
    }
    /// The last pin/delete/clear failure, shown inline; the list itself stays usable.
    public private(set) var actionProblem: Problem?
    /// The entry the person asked to run again. The Documents feature runs it, then calls `didHandleRerun()`.
    public private(set) var rerunRequest: QueryHistoryEntry?

    private let store: any QueryHistoryStore
    private let clock: any Clock<Duration>
    private let debounce: Duration
    private let limit: Int
    private var searchTask: Task<Void, Never>?
    private var generation = 0

    public static let defaultDebounce: Duration = .milliseconds(250)

    public init(
        connectionID: UUID, namespace: MongoNamespace, store: any QueryHistoryStore,
        clock: any Clock<Duration> = ContinuousClock(), debounce: Duration = QueryHistoryModel.defaultDebounce,
        limit: Int = 200
    ) {
        self.connectionID = connectionID
        self.namespace = namespace
        self.store = store
        self.clock = clock
        self.debounce = debounce
        self.limit = limit
    }

    public var selectedEntry: QueryHistoryEntry? {
        guard let selection else { return nil }
        return entries.value?.first { $0.id == selection }
    }

    /// True when a search is active but nothing matches (vs. no history at all).
    public var hasNoSearchResults: Bool {
        entries.value?.isEmpty == true && !searchText.trimmingCharacters(in: .whitespaces).isEmpty
    }

    public func loadIfNeeded() async {
        guard case .idle = entries else { return }
        await reload()
    }

    /// Loads now with the current search text (a pending debounced search is superseded).
    public func reload() async {
        searchTask?.cancel()
        await load()
    }

    private func load() async {
        generation += 1
        let current = generation
        if entries.value == nil { entries = .loading(progress: nil) }
        do {
            let loaded = try await store.entries(
                connection: connectionID, namespace: namespace, search: searchText, limit: limit)
            guard current == generation else { return }
            entries = .loaded(loaded)
            if let selection, !loaded.contains(where: { $0.id == selection }) { self.selection = nil }
        } catch {
            guard current == generation else { return }
            entries = .failed(Problem.unexpected(error))
        }
    }

    /// Remembers an executed query and refreshes the list.
    public func record(_ entry: QueryHistoryEntry) async {
        await perform { try await $0.record(entry) }
    }

    public func setPinned(_ isPinned: Bool, for id: QueryHistoryEntry.ID) async {
        await perform { try await $0.setPinned(isPinned, id: id) }
    }

    public func togglePinned(_ id: QueryHistoryEntry.ID) async {
        guard let entry = entries.value?.first(where: { $0.id == id }) else { return }
        await setPinned(!entry.isPinned, for: id)
    }

    public func delete(_ id: QueryHistoryEntry.ID) async {
        await perform { try await $0.delete(id) }
    }

    /// Clears this collection's history; pinned entries stay.
    public func clear() async {
        let connectionID = connectionID
        let namespace = namespace
        await perform { try await $0.clear(connection: connectionID, namespace: namespace) }
    }

    /// Asks for `id` (or the selected entry) to be run again.
    public func rerun(_ id: QueryHistoryEntry.ID? = nil) {
        guard let id = id ?? selection, let entry = entries.value?.first(where: { $0.id == id }) else { return }
        rerunRequest = entry
    }

    public func didHandleRerun() {
        rerunRequest = nil
    }

    /// Waits for a debounced search that is scheduled or running (for tests and callers that need the result).
    package func waitForPendingSearch() async {
        await searchTask?.value
    }

    private func perform(_ action: (any QueryHistoryStore) async throws -> Void) async {
        do {
            try await action(store)
            actionProblem = nil
        } catch {
            actionProblem = Problem.unexpected(error)
        }
        await reload()
    }

    private func scheduleSearch() {
        searchTask?.cancel()
        let clock = clock
        let debounce = debounce
        searchTask = Task {
            do { try await clock.sleep(for: debounce) } catch { return }
            await self.load()
        }
    }
}
