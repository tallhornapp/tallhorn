import BisonDomain
import Foundation
import Observation
import SuiteCore

/// The database overview (UI-08): every collection in a database with its size, document and index numbers, and
/// the database's totals. Collections list first; statistics follow a few at a time and stop when the user leaves
/// (the calling task is cancelled), picking up where they left off on return.
///
/// The view runs `load()` in a task keyed by `loadGeneration`: Refresh and Refresh Statistics only reset what they
/// re-read and bump it, so the old load is cancelled, the new one runs in the view's task (and stops when the user
/// leaves), and a load from before a refresh never writes into the new list.
@Observable
public final class DatabaseOverviewModel {
    /// One collection's statistics.
    nonisolated public enum Stats: Hashable, Sendable {
        case pending
        case loaded(CollectionStats)
        /// Views have none; also used after the server refused access.
        case notApplicable
        case failed(Problem)
    }

    nonisolated public struct Row: Identifiable, Hashable, Sendable {
        public var info: CollectionInfo
        public var stats: Stats
        /// The shortest TTL index's seconds, once the indexes are read (QA F-M4-6: only a collection-level
        /// `expireAfterSeconds` was badged, never a TTL index).
        public var ttlIndexSeconds: Int64?
        /// From the cluster's catalog when it can be read; nil means unknown (QA F-M20-1: a collection sharded but
        /// still on one shard went unbadged).
        public var isSharded: Bool?
        public var id: String { info.name }

        public init(info: CollectionInfo, stats: Stats, ttlIndexSeconds: Int64? = nil, isSharded: Bool? = nil) {
            self.info = info
            self.stats = stats
            self.ttlIndexSeconds = ttlIndexSeconds
            self.isSharded = isSharded
        }

        public var loaded: CollectionStats? {
            if case .loaded(let stats) = stats { return stats }
            return nil
        }

        /// Time-series collections report buckets, not measurements, so their count and average aren't shown.
        public var documentCount: Int64? { info.kind == .timeseries ? nil : loaded?.count }
        public var averageDocumentSize: Int64? { info.kind == .timeseries ? nil : loaded?.averageDocumentSize }

        public var badges: [CollectionBadge] {
            var badges = info.properties.badges
            if info.kind == .timeseries, info.properties.timeField == nil {
                badges.insert(.timeseries(timeField: nil), at: 0)
            }
            if info.properties.expireAfterSeconds == nil, let ttl = ttlIndexSeconds {
                badges.append(.ttlIndex(afterSeconds: ttl))
            }
            // Without the catalog, data on more than one shard is the only sign.
            let shards = loaded?.shards ?? 0
            // 0 shards: the catalog says sharded, but no statistics say where the data is.
            if isSharded ?? (shards > 1) { badges.append(.sharded(shards: shards)) }
            return badges
        }
    }

    /// The overview's sortable columns.
    nonisolated public enum Column: String, CaseIterable, Sendable {
        case name, documents, dataSize, storageSize, averageSize, indexes, indexSize, properties

        /// Numbers sort largest first on the first click.
        public var sortsAscendingFirst: Bool { self == .name || self == .properties }
    }

    nonisolated public struct Sort: Hashable, Sendable {
        public var column: Column
        public var ascending: Bool
        public init(_ column: Column, ascending: Bool) {
            self.column = column
            self.ascending = ascending
        }
    }

    public let database: String
    /// The collections and their statistics so far.
    public var collections: Loadable<[Row]> { listState.map { _ in rows.all } }
    public private(set) var totals: DatabaseStats?
    /// Set once the server refuses statistics; the grid still lists collections.
    public private(set) var statsProblem: Problem?
    public var filterText = "" {
        didSet { if filterText != oldValue { arrangeRows() } }
    }
    public var sort = Sort(.name, ascending: true) {
        didSet { if sort != oldValue { arrangeRows() } }
    }
    /// Bumped by Refresh and Refresh Statistics; the view's loading task is keyed by it.
    public private(set) var loadGeneration = 0

    private let client: any DatabaseClient
    private let maxTimeMS: Int32
    private let concurrency: Int
    /// Whether the list is idle, loading, failed or loaded; the rows themselves are in `rows`.
    private var listState: Loadable<Void> = .idle
    private var rows = OverviewRows<Row> { _, _ in false }

    public init(database: String, client: any DatabaseClient, maxTimeMS: Int32 = 5_000, concurrency: Int = 4) {
        self.database = database
        self.client = client
        self.maxTimeMS = maxTimeMS
        self.concurrency = max(1, concurrency)
        arrangeRows()
    }

    /// The rows to show: filtered by name and sorted, kept in order as statistics arrive.
    public var visibleRows: [Row] { rows.visible }

    /// How many collections are still waiting for statistics.
    public var pendingCount: Int { rows.all.count { $0.stats == .pending } }

    /// Sets the sort from a header click. Missing values always sort last.
    public func sort(by column: Column, ascending: Bool) { sort = Sort(column, ascending: ascending) }

    /// Lists collections (once) and fetches the statistics still missing. Stops quietly when cancelled, and when a
    /// refresh replaced it.
    public func load() async {
        let generation = loadGeneration
        if listState.value == nil {
            listState = .loading(progress: nil)
            do {
                let infos = try await client.listCollections(in: database)
                guard generation == loadGeneration else { return }
                rows.set(infos.map { Row(info: $0, stats: $0.kind == .view ? .notApplicable : .pending) })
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
        await withTaskGroup { group in
            group.addTask { [client, database, maxTimeMS] in
                Fetched.database(await Result { try await client.databaseStats(database, maxTimeMS: maxTimeMS) })
            }
            group.addTask { [client, database, maxTimeMS] in
                Fetched.sharded(
                    await Result { try await client.shardedCollections(in: database, maxTimeMS: maxTimeMS) })
            }
            var waiting = rows.all.filter { $0.stats == .pending }.map(\.info.name)[...]
            var running = 2
            func startNext() {
                guard let name = waiting.popFirst() else { return }
                running += 1
                group.addTask { [client, database, maxTimeMS] in
                    let namespace = MongoNamespace(database: database, collection: name)
                    let stats = await Result { try await client.collectionStats(of: namespace, maxTimeMS: maxTimeMS) }
                    guard case .success = stats else { return .collection(name, stats, ttlIndexSeconds: nil) }
                    // Best effort: a badge isn't worth an error.
                    let indexes = try? await client.indexSpecs(in: namespace, maxTimeMS: maxTimeMS)
                    return .collection(
                        name, stats, ttlIndexSeconds: indexes?.compactMap(\.expireAfterSeconds).min())
                }
            }
            for _ in 0..<concurrency { startNext() }
            while running > 0, let fetched = await group.next() {
                running -= 1
                if Task.isCancelled || generation != loadGeneration {
                    group.cancelAll()
                    continue
                }
                if apply(fetched) {
                    group.cancelAll()
                    waiting = []
                    continue
                }
                // The dbStats and catalog answers free no collection slot.
                if case .collection = fetched { startNext() }
            }
        }
    }

    /// Forgets everything; the view's task then loads again.
    public func refresh() {
        listState = .idle
        rows.set([])
        totals = nil
        statsProblem = nil
        loadGeneration += 1
    }

    /// Reads some collections' statistics again (the row menu's Refresh Statistics); the view's task reads them.
    public func refreshStats(of names: some Sequence<String>) {
        var marked = false
        for name in names {
            guard let index = rows.index(of: name), rows[index].info.kind != .view else { continue }
            setStats(.pending, at: index)
            marked = true
        }
        guard marked else { return }
        // A refusal stopped statistics; asking again tries once more (and stops again if it's still refused).
        statsProblem = nil
        loadGeneration += 1
    }

    // MARK: Display

    /// "–" stands for "not known"; a real zero shows as "0 B".
    public static let unknown = "–"

    public static func bytes(_ value: Int64?) -> String { value.map(ByteFormat.string) ?? unknown }

    public static func number(_ value: Int64?, locale: Locale = .current) -> String {
        value.map { $0.formatted(.number.locale(locale)) } ?? unknown
    }

    /// The header line: "12 collections · 2 views · 1.2M documents · 340 MB data · 96 MB storage · 12 MB indexes".
    /// Storage and indexes are apart, as in the table; the connection overview's "on disk" is their sum (QA F-M4-7).
    /// Counts come from the list; sizes from `dbStats`, or the collections' own numbers until it answers.
    public func summary(locale: Locale = .current) -> String { summaryParts(locale: locale).joined(separator: " · ") }

    /// The header's title: "12 collections" (empty until the list arrives).
    public func title(locale: Locale = .current) -> String { summaryParts(locale: locale).first ?? "" }

    /// The header's subtitle: everything after the collection count.
    public func subtitle(locale: Locale = .current) -> String {
        summaryParts(locale: locale).dropFirst().joined(separator: " · ")
    }

    private func summaryParts(locale: Locale) -> [String] {
        guard let rows = collections.value else { return [] }
        let views = rows.count { $0.info.kind == .view }
        var parts = [
            Self.inflected(
                AttributedString(
                    localized: "databaseOverview.collectionCount",
                    defaultValue: "^[\(rows.count - views) collection](inflect: true)"))
        ]
        if views > 0 {
            parts.append(
                Self.inflected(
                    AttributedString(
                        localized: "databaseOverview.viewCount", defaultValue: "^[\(views) view](inflect: true)"))
            )
        }
        // An empty database has nothing to add up; zeros would only be noise.
        guard rows.count > views else { return parts }
        let loaded = rows.compactMap(\.loaded)
        func sum(_ key: KeyPath<CollectionStats, Int64?>) -> Int64? {
            let values = loaded.compactMap { $0[keyPath: key] }
            return values.isEmpty ? nil : values.reduce(0, &+)
        }
        // Sums are only honest once every collection has answered.
        let complete = rows.allSatisfy { $0.loaded != nil || $0.stats == .notApplicable }
        let objects = totals?.objects ?? (complete ? sum(\.count) : nil)
        if let objects {
            let compact = objects.formatted(.number.notation(.compactName).locale(locale))
            parts.append(
                objects == 1
                    ? String(localized: "databaseOverview.oneDocument", defaultValue: "1 document")
                    : String(localized: "databaseOverview.documents", defaultValue: "\(compact) documents"))
        }
        if let data = totals?.dataSize ?? (complete ? sum(\.dataSize) : nil) {
            parts.append(String(localized: "databaseOverview.data", defaultValue: "\(Self.bytes(data)) data"))
        }
        if let storage = totals?.storageSize ?? (complete ? sum(\.storageSize) : nil) {
            parts.append(String(localized: "databaseOverview.storage", defaultValue: "\(Self.bytes(storage)) storage"))
        }
        if let indexes = totals?.indexSize ?? (complete ? sum(\.indexSize) : nil) {
            parts.append(String(localized: "databaseOverview.indexes", defaultValue: "\(Self.bytes(indexes)) indexes"))
        }
        if let used = totals?.filesystemUsed, let total = totals?.filesystemTotal, total > 0 {
            parts.append(
                String(
                    localized: "databaseOverview.volumeOfUsed",
                    defaultValue: "volume \(Self.bytes(used)) of \(Self.bytes(total)) used"))
        }
        return parts
    }

    /// "1 collection" / "2 collections" through automatic grammar agreement.
    private static func inflected(_ text: AttributedString) -> String { String(text.characters) }

    /// The Storage column's tooltip: what the number means and how much of it is free.
    public static func storageHelp(_ stats: CollectionStats?) -> String {
        let meaning = String(
            localized: "databaseOverview.spaceAllocatedOnDisk",
            defaultValue: "Space allocated on disk for the documents, after compression.")
        guard let free = stats?.freeStorageSize, free > 0 else { return meaning }
        return meaning + " "
            + String(localized: "databaseOverview.ofItIsFree", defaultValue: "\(bytes(free)) of it is free for reuse.")
    }

    // MARK: Private

    private enum Fetched: Sendable {
        case database(Result<DatabaseStats, any Error>)
        case sharded(Result<Set<String>, any Error>)
        case collection(String, Result<CollectionStats, any Error>, ttlIndexSeconds: Int64?)
    }

    /// Records a result; true when the server refused access, so the rest shouldn't be asked for.
    private func apply(_ fetched: Fetched) -> Bool {
        switch fetched {
        case .database(.success(let stats)):
            totals = stats
        case .database(.failure(let error)):
            if let refusal = error as? StatsNotAllowed { return refuse(refusal) }
        case .sharded(.success(let names)):
            rows.updateAll { $0.isSharded = names.contains($0.info.name) }
        case .sharded(.failure):
            break  // the catalog can't be read: data on several shards still shows
        case .collection(let name, let result, let ttl):
            guard let index = rows.index(of: name) else { return false }
            switch result {
            case .success(let stats):
                rows.update(at: index) { $0.ttlIndexSeconds = ttl }
                setStats(.loaded(stats), at: index)
            case .failure(let refusal as StatsNotAllowed): return refuse(refusal)
            case .failure(is CancellationError): setStats(statsProblem == nil ? .pending : .notApplicable, at: index)
            case .failure(let error): setStats(.failed(Problem.unexpected(error)), at: index)
            }
        }
        return false
    }

    private func refuse(_ refusal: StatsNotAllowed) -> Bool {
        statsProblem = refusal.problem
        rows.updateAll { if $0.stats == .pending { $0.stats = .notApplicable } }
        return true
    }

    private func setStats(_ stats: Stats, at index: Int) {
        rows.update(at: index) { $0.stats = stats }
    }

    private func arrangeRows() {
        let sort = sort
        rows.arrange(filter: filterText) { Self.precedes($0, $1, by: sort) }
    }

    /// The table's order: names ascending or descending, numbers by `sort` with missing ones last, and properties
    /// grouped with plain collections last; ties go by name.
    nonisolated static func precedes(_ a: Row, _ b: Row, by sort: Sort) -> Bool {
        func number(_ row: Row) -> Int64? {
            switch sort.column {
            case .documents: row.documentCount
            case .dataSize: row.loaded?.dataSize
            case .storageSize: row.loaded?.storageSize
            case .averageSize: row.averageDocumentSize
            case .indexes: row.loaded?.indexCount
            case .indexSize: row.loaded?.indexSize
            case .name, .properties: nil
            }
        }
        func byName(_ a: Row, _ b: Row) -> Bool {
            a.info.name.localizedStandardCompare(b.info.name) == .orderedAscending
        }
        switch sort.column {
        case .name:
            return sort.ascending ? byName(a, b) : byName(b, a)
        case .properties:
            let left = a.badges.map(\.title).joined(separator: " ")
            let right = b.badges.map(\.title).joined(separator: " ")
            if left == right { return byName(a, b) }
            // Collections without properties go last either way.
            if left.isEmpty || right.isEmpty { return right.isEmpty }
            let order = left.localizedStandardCompare(right) == .orderedAscending
            return sort.ascending ? order : !order
        default:
            switch (number(a), number(b)) {
            case (let x?, let y?) where x != y: return sort.ascending ? x < y : x > y
            case (.some, nil): return true
            case (nil, .some): return false
            default: return byName(a, b)
            }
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
