import BisonDomain
import BisonFeatures
import Foundation
import Synchronization

/// An in-memory `QueryHistoryStore` with the same rules as `StoredQueryHistory`: de-duplication of repeated runs,
/// pinned-first ordering, word-prefix search and per-collection retention. `failing` makes every call throw.
public final class InMemoryQueryHistory: QueryHistoryStore {
    private struct State {
        var entries: [QueryHistoryEntry] = []
        var failing = false
        var calls: [String] = []
    }

    private let state: Mutex<State>
    private let retention: Int

    public init(_ entries: [QueryHistoryEntry] = [], retention: Int = StoredQueryHistory.defaultRetention) {
        state = Mutex(State(entries: entries))
        self.retention = retention
    }

    /// Everything stored, in insertion order.
    public var all: [QueryHistoryEntry] { state.withLock { $0.entries } }
    /// Names of the store methods called so far, in order.
    public var calls: [String] { state.withLock { $0.calls } }

    public func setFailing(_ failing: Bool) { state.withLock { $0.failing = failing } }

    private func access<T>(_ call: String, _ body: (inout State) -> T) throws -> T {
        try state.withLock { state in
            state.calls.append(call)
            if state.failing { throw FakeError("query history \(call)") }
            return body(&state)
        }
    }

    public func record(_ entry: QueryHistoryEntry) async throws -> QueryHistoryEntry {
        let retention = retention
        return try access("record") { state in
            let inNamespace = state.entries.indices.filter {
                state.entries[$0].connectionID == entry.connectionID && state.entries[$0].namespace == entry.namespace
            }
            if let latest = inNamespace.max(by: { state.entries[$0].executedAt < state.entries[$1].executedAt }),
                state.entries[latest].fingerprint == entry.fingerprint
            {
                var repeated = entry
                repeated.id = state.entries[latest].id
                repeated.isPinned = state.entries[latest].isPinned
                state.entries[latest] = repeated
                return repeated
            }
            state.entries.append(entry)
            let unpinned = state.entries.filter {
                $0.connectionID == entry.connectionID && $0.namespace == entry.namespace && !$0.isPinned
            }
            let dropped = Set(unpinned.sorted { $0.executedAt > $1.executedAt }.dropFirst(retention).map(\.id))
            state.entries.removeAll { dropped.contains($0.id) }
            return entry
        }
    }

    public func entries(connection: UUID, namespace: MongoNamespace, search: String, limit: Int) async throws
        -> [QueryHistoryEntry]
    {
        let words = Self.words(in: search)
        return try access("entries") { state in
            let matching = state.entries.filter { entry in
                guard entry.connectionID == connection, entry.namespace == namespace else { return false }
                let indexed = Self.words(
                    in: [entry.filter, entry.projection, entry.sort, entry.collation, entry.pipeline].joined(
                        separator: " "))
                return words.allSatisfy { word in indexed.contains { $0.hasPrefix(word) } }
            }
            let ordered = matching.enumerated().sorted { a, b in
                if a.element.isPinned != b.element.isPinned { return a.element.isPinned }
                if a.element.executedAt != b.element.executedAt { return a.element.executedAt > b.element.executedAt }
                return a.offset > b.offset
            }
            return Array(ordered.map(\.element).prefix(max(limit, 0)))
        }
    }

    public func setPinned(_ isPinned: Bool, id: UUID) async throws {
        try access("setPinned") { state in
            for index in state.entries.indices where state.entries[index].id == id {
                state.entries[index].isPinned = isPinned
            }
        }
    }

    public func delete(_ id: UUID) async throws {
        try access("delete") { state in state.entries.removeAll { $0.id == id } }
    }

    public func clear(connection: UUID, namespace: MongoNamespace?, includingPinned: Bool) async throws {
        try access("clear") { state in
            state.entries.removeAll {
                $0.connectionID == connection && (namespace == nil || $0.namespace == namespace)
                    && (includingPinned || !$0.isPinned)
            }
        }
    }

    /// Lower-cased runs of letters and digits — roughly what the FTS5 `unicode61` tokenizer produces.
    private static func words(in text: String) -> [String] {
        text.lowercased().split { !($0.isLetter || $0.isNumber) }.map(String.init)
    }
}
