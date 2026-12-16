import Foundation
import Synchronization

/// Where saved queries live (QRY-05). Stored locally only; query text can hold values the user typed, so it's
/// treated like query history, never exported or sent anywhere.
nonisolated public protocol SavedQueryStore: Sendable {
    /// Every saved query, by folder then name.
    func all() async throws -> [SavedQuery]
    /// Inserts or replaces by `id`.
    func save(_ query: SavedQuery) async throws
    func delete(_ id: UUID) async throws
    /// Removes the collection queries of a connection that was deleted. Global queries stay.
    func deleteQueries(ofConnection connectionID: UUID) async throws
}

extension Array where Element == SavedQuery {
    /// Folder, then name, case-insensitively; the top level first.
    public func sortedForDisplay() -> [SavedQuery] {
        sorted {
            let lhs = ($0.folder ?? "", $0.name)
            let rhs = ($1.folder ?? "", $1.name)
            if lhs.0.localizedStandardCompare(rhs.0) != .orderedSame {
                return lhs.0.localizedStandardCompare(rhs.0) == .orderedAscending
            }
            return lhs.1.localizedStandardCompare(rhs.1) == .orderedAscending
        }
    }
}

/// Saved queries in memory: demo mode, previews and tests.
nonisolated public final class InMemorySavedQueries: SavedQueryStore {
    private let queries: Mutex<[UUID: SavedQuery]>

    public init(_ queries: [SavedQuery] = []) {
        self.queries = Mutex(Dictionary(uniqueKeysWithValues: queries.map { ($0.id, $0) }))
    }

    public func all() async throws -> [SavedQuery] { queries.withLock { Array($0.values) }.sortedForDisplay() }
    public func save(_ query: SavedQuery) async throws { queries.withLock { $0[query.id] = query } }
    public func delete(_ id: UUID) async throws { _ = queries.withLock { $0.removeValue(forKey: id) } }
    public func deleteQueries(ofConnection connectionID: UUID) async throws {
        queries.withLock { stored in
            stored = stored.filter { _, query in
                if case .collection(let id, _) = query.scope { return id != connectionID }
                return true
            }
        }
    }
}
