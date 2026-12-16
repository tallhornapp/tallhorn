import BisonDomain
import Foundation
import Observation
import SuiteCore

/// The connection overview (UI-09): every database on a deployment with its size and `dbStats` totals. Databases
/// list first; statistics follow a few at a time, stop when the user leaves, and resume on return.
///
/// A refusal on `admin`, `config` or `local` (which users who can read every other database often can't) marks
/// that row only; a refusal on a user database stops the statistics for all.
///
/// The view runs `load()` in a task keyed by `loadGeneration`: Refresh only resets the list and bumps it, so the old
/// load is cancelled, the new one stops when the user leaves, and a load from before a refresh never writes into
/// the new list.
@Observable
public final class ConnectionOverviewModel {
    nonisolated public enum Stats: Hashable, Sendable {
        case pending
        case loaded(DatabaseStats)
        /// After the server refused access.
        case notApplicable
        case failed(Problem)
    }

    nonisolated public struct Row: Identifiable, Hashable, Sendable {
        public var info: DatabaseInfo
        public var stats: Stats
        /// Collections and views as the database overview counts them (time-series collections are collections;
        /// `system.*` aren't), once listed. `dbStats` counts its own way (QA F-M4-11: 4 where the database said 3).
        public var listedCollections: Int?
        public var listedViews: Int?
        public var id: String { info.name }

        public init(info: DatabaseInfo, stats: Stats, listedCollections: Int? = nil, listedViews: Int? = nil) {
            self.info = info
            self.stats = stats
            self.listedCollections = listedCollections
            self.listedViews = listedViews
        }

        /// The Collections column: the listed count, or `dbStats`' own when the list couldn't be read.
        public var collectionCount: Int64? { listedCollections.map(Int64.init) ?? loaded?.collections }

        public var loaded: DatabaseStats? {
            if case .loaded(let stats) = stats { return stats }
            return nil
        }

        /// admin, config and local belong to the server, not the user.
        public var isSystem: Bool { ["admin", "config", "local"].contains(info.name) }
    }

    nonisolated public enum Column: String, CaseIterable, Sendable {
        case name, sizeOnDisk, collections, documents, dataSize, storageSize, indexes, indexSize

        /// Numbers sort largest first on the first click.
        public var sortsAscendingFirst: Bool { self == .name }
    }

    nonisolated public struct Sort: Hashable, Sendable {
        public var column: Column
        public var ascending: Bool
        public init(_ column: Column, ascending: Bool) {
            self.column = column
            self.ascending = ascending
        }
    }

    /// The databases and their statistics so far.
    public var databases: Loadable<[Row]> { listState.map { _ in rows.all } }
    /// Set once the server refuses statistics; the list still shows.
    public private(set) var statsProblem: Problem?
    public var filterText = "" {
        didSet { if filterText != oldValue { arrangeRows() } }
    }
    public var sort = Sort(.name, ascending: true) {
        didSet { if sort != oldValue { arrangeRows() } }
    }
    /// Bumped by Refresh; the view's loading task is keyed by it.
    public private(set) var loadGeneration = 0

    private let client: any DatabaseClient
    private let maxTimeMS: Int32
    private let concurrency: Int
    /// Whether the list is idle, loading, failed or loaded; the rows themselves are in `rows`.
    private var listState: Loadable<Void> = .idle
    private var rows = OverviewRows<Row> { _, _ in false }

    public init(client: any DatabaseClient, maxTimeMS: Int32 = 5_000, concurrency: Int = 4) {
        self.client = client
        self.maxTimeMS = maxTimeMS
        self.concurrency = max(1, concurrency)
        arrangeRows()
    }

    /// The rows to show: filtered by name and sorted (missing numbers last), kept in order as statistics arrive.
    public var visibleRows: [Row] { rows.visible }

    public var pendingCount: Int { rows.all.count { $0.stats == .pending } }

    public func sort(by column: Column, ascending: Bool) { sort = Sort(column, ascending: ascending) }

    /// Lists databases (once) and fetches the statistics still missing. Stops quietly when cancelled, and when a
    /// refresh replaced it.
    public func load() async {
        let generation = loadGeneration
        if listState.value == nil {
            listState = .loading(progress: nil)
            do {
                let infos = try await client.listDatabases()
                guard generation == loadGeneration else { return }
                rows.set(infos.map { Row(info: $0, stats: .pending) })
                listState = .loaded(())
            } catch is CancellationError {
                if generation == loadGeneration { listState = .idle }
                return
            } catch {
                if generation == loadGeneration { listState = .failed(Problem.unexpected(error)) }
                return
            }
        }
        guard statsProblem == nil else { return }
        await withTaskGroup(of: Fetched.self) { group in
            var waiting = rows.all.filter { $0.stats == .pending }.map(\.id)[...]
            var running = 0
            func startNext() {
                guard let name = waiting.popFirst() else { return }
                running += 1
                group.addTask { [client, maxTimeMS] in
                    let result = await Result { try await client.databaseStats(name, maxTimeMS: maxTimeMS) }
                    guard case .success = result else { return Fetched(name: name, result: result, listed: nil) }
                    // Best effort: without it the column shows dbStats' count.
                    let listed = try? await client.listCollections(in: name, maxTimeMS: maxTimeMS)
                    return Fetched(name: name, result: result, listed: listed)
                }
            }
            for _ in 0..<concurrency { startNext() }
            while running > 0, let fetched = await group.next() {
                running -= 1
                if Task.isCancelled || generation != loadGeneration {
                    group.cancelAll()
                    continue
                }
                if apply(fetched.result, to: fetched.name, listed: fetched.listed) {
                    group.cancelAll()
                    waiting = []
                    continue
                }
                startNext()
            }
        }
    }

    /// Forgets everything; the view's task then loads again.
    public func refresh() {
        listState = .idle
        rows.set([])
        statsProblem = nil
        loadGeneration += 1
    }

    // MARK: Display

    /// The header's title: "5 databases" (empty until the list arrives).
    public func title() -> String {
        guard let rows = databases.value else { return "" }
        return String(
            AttributedString(
                localized: "connectionOverview.databaseCount",
                defaultValue: "^[\(rows.count) database](inflect: true)"
            ).characters)
    }

    /// The header's subtitle: the total size on disk and, once every database answered, the document count (of the
    /// databases the user may read, unless statistics were refused altogether).
    public func subtitle(locale: Locale = .current) -> String {
        guard let rows = databases.value else { return "" }
        var parts: [String] = []
        let sizes = rows.compactMap(\.info.sizeOnDisk)
        if !sizes.isEmpty {
            parts.append(
                String(
                    localized: "connectionOverview.onDisk",
                    defaultValue: "\(ByteFormat.string(sizes.reduce(0, &+))) on disk"))
        }
        let loaded = rows.compactMap(\.loaded)
        let answered = rows.allSatisfy { $0.loaded != nil || $0.stats == .notApplicable }
        if !loaded.isEmpty, answered, statsProblem == nil {
            let objects = loaded.compactMap(\.objects).reduce(0, &+)
            let compact = objects.formatted(.number.notation(.compactName).locale(locale))
            parts.append(
                objects == 1
                    ? String(localized: "connectionOverview.oneDocument", defaultValue: "1 document")
                    : String(localized: "connectionOverview.documents", defaultValue: "\(compact) documents"))
        }
        return parts.joined(separator: " · ")
    }

    // MARK: Private

    private struct Fetched: Sendable {
        let name: String
        let result: Result<DatabaseStats, any Error>
        let listed: [CollectionInfo]?
    }

    /// Records a result; true when the server refused access to a user database, so the rest shouldn't be asked
    /// for. A refused `admin`, `config` or `local` only marks its own row.
    private func apply(_ result: Result<DatabaseStats, any Error>, to name: String, listed: [CollectionInfo]?) -> Bool {
        guard let index = rows.index(of: name) else { return false }
        let stats: Stats
        switch result {
        case .success(let loaded):
            stats = .loaded(loaded)
            if let listed {
                rows.update(at: index) {
                    $0.listedCollections = listed.count { $0.kind != .view }
                    $0.listedViews = listed.count { $0.kind == .view }
                }
            }
        case .failure(let refusal as StatsNotAllowed):
            rows.update(at: index) { $0.stats = .notApplicable }
            guard !rows[index].isSystem else { return false }
            statsProblem = refusal.problem
            rows.updateAll { if $0.stats == .pending { $0.stats = .notApplicable } }
            return true
        case .failure(is CancellationError):
            stats = statsProblem == nil ? .pending : .notApplicable
        case .failure(let error):
            stats = .failed(Problem.unexpected(error))
        }
        rows.update(at: index) { $0.stats = stats }
        return false
    }

    private func arrangeRows() {
        let sort = sort
        rows.arrange(filter: filterText) { Self.precedes($0, $1, by: sort) }
    }

    /// The table's order: names ascending or descending, numbers by `sort` with missing ones last; ties go by name.
    nonisolated static func precedes(_ a: Row, _ b: Row, by sort: Sort) -> Bool {
        func number(_ row: Row) -> Int64? {
            switch sort.column {
            case .name: nil
            case .sizeOnDisk: row.info.sizeOnDisk
            case .collections: row.collectionCount
            case .documents: row.loaded?.objects
            case .dataSize: row.loaded?.dataSize
            case .storageSize: row.loaded?.storageSize
            case .indexes: row.loaded?.indexes
            case .indexSize: row.loaded?.indexSize
            }
        }
        func byName(_ a: Row, _ b: Row) -> Bool {
            a.info.name.localizedStandardCompare(b.info.name) == .orderedAscending
        }
        if sort.column == .name { return sort.ascending ? byName(a, b) : byName(b, a) }
        switch (number(a), number(b)) {
        case (let x?, let y?) where x != y: return sort.ascending ? x < y : x > y
        case (.some, nil): return true
        case (nil, .some): return false
        default: return byName(a, b)
        }
    }
}

extension Result where Failure == any Error {
    fileprivate init(catching body: () async throws -> Success) async {
        do {
            self = .success(try await body())
        } catch {
            self = .failure(error)
        }
    }
}
