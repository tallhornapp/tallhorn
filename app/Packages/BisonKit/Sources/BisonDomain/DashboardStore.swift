import Foundation
import Synchronization

/// Which local connection each dashboard alias means on this Mac (DSH-02). Kept locally, never in the shared file.
public struct DashboardBindings: Hashable, Sendable {
    public var connections: [String: UUID]

    public init(_ connections: [String: UUID] = [:]) { self.connections = connections }

    /// The connection for `alias`: the one the user chose, if it still exists; otherwise the only connection whose
    /// name matches the alias (ignoring case and diacritics). Nil when it's ambiguous or unknown.
    public func resolve(_ alias: String, among available: [(id: UUID, name: String)]) -> UUID? {
        if let chosen = connections[alias], available.contains(where: { $0.id == chosen }) { return chosen }
        let matches = available.filter {
            $0.name.compare(alias, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
        }
        return matches.count == 1 ? matches[0].id : nil
    }
}

/// A dashboard in the folder: its id (the file name without `.dashboard.json`) and title.
public struct DashboardSummary: Identifiable, Hashable, Sendable {
    public var id: String
    public var title: String
    /// Set when the file can't be read; the title is then the file name.
    public var problem: String?

    public init(id: String, title: String, problem: String? = nil) {
        self.id = id
        self.title = title
        self.problem = problem
    }
}

/// A dashboard file's exact bytes when Bison read or wrote it: a save checks the file still holds them, so it never
/// overwrites a change made outside Bison since (DSH-01: a `git pull`, another editor).
public struct DashboardRevision: Hashable, Sendable {
    public let bytes: Data

    public init(_ bytes: Data) { self.bytes = bytes }
}

/// The file changed outside Bison since it was read or last saved, so nothing was written.
public struct DashboardFileChanged: LocalizedError, Hashable, Sendable {
    public init() {}

    public var errorDescription: String? {
        String(localized: "dashboardStore.theFileChanged", defaultValue: "The file changed outside Tallhorn.")
    }
}

/// Where dashboards are kept (DSH-01): a folder of `.dashboard.json` files.
public protocol DashboardStore: Sendable {
    /// Dashboards sorted by title.
    func list() async throws -> [DashboardSummary]
    /// The dashboard `id`, and its file's revision for a later `save`.
    func read(_ id: String) async throws -> (dashboard: Dashboard, revision: DashboardRevision)
    /// Replaces the dashboard `id` (writes nothing when the bytes wouldn't change) and returns the file's revision.
    /// With `expected`, only while the file is still at that revision: otherwise it throws `DashboardFileChanged`.
    func save(_ dashboard: Dashboard, id: String, replacing expected: DashboardRevision?) async throws
        -> DashboardRevision
    /// A new file named after the title, made unique. Returns its id.
    func create(_ dashboard: Dashboard) async throws -> String
    /// Moves the file to the Trash (or deletes it where there's no Trash).
    func delete(_ id: String) async throws
}

extension DashboardStore {
    public func load(_ id: String) async throws -> Dashboard { try await read(id).dashboard }

    /// Replaces the dashboard `id` whatever the file holds now.
    public func save(_ dashboard: Dashboard, id: String) async throws {
        _ = try await save(dashboard, id: id, replacing: nil)
    }
}

extension Array where Element == DashboardSummary {
    public func sortedByTitle() -> [DashboardSummary] {
        sorted {
            let order = $0.title.localizedStandardCompare($1.title)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }
}

/// Unique ids for a new dashboard: the title's file stem, then "Stem 2", "Stem 3", …
public enum DashboardNaming {
    /// Names are compared by `skeleton`, so a look-alike of an existing file ("Rеvenue" with a Cyrillic е) gets a
    /// number too, and the two files never read the same.
    public static func uniqueID(for title: String, existing: Set<String>) -> String {
        let stem = DashboardFile.fileStem(for: title)
        let taken = Set(existing.map(skeleton))
        guard taken.contains(skeleton(stem)) else { return stem }
        var index = 2
        while taken.contains(skeleton("\(stem) \(index)")) { index += 1 }
        return "\(stem) \(index)"
    }

    /// What a name looks like, roughly: transliterated to Latin, accents and case dropped ("Rеvenue", "RÉVENUE" and
    /// "revenue" share one). Not a full confusables check (UTS #39), but it covers letters other scripts share with
    /// Latin, which is how a look-alike file name is made.
    public static func skeleton(_ name: String) -> String {
        name.applyingTransform(StringTransform("Any-Latin; Latin-ASCII; Lower"), reverse: false) ?? name.lowercased()
    }
}

/// In memory, for tests and the demo catalog.
public final class InMemoryDashboards: DashboardStore {
    private let state: Mutex<[String: Dashboard]>

    public init(_ dashboards: [String: Dashboard] = [:]) { state = Mutex(dashboards) }

    public func list() async throws -> [DashboardSummary] {
        state.withLock { $0.map { DashboardSummary(id: $0.key, title: $0.value.title) } }.sortedByTitle()
    }

    public func read(_ id: String) async throws -> (dashboard: Dashboard, revision: DashboardRevision) {
        guard let dashboard = state.withLock({ $0[id] }) else { throw CocoaError(.fileNoSuchFile) }
        return (dashboard, DashboardRevision(DashboardFile.encode(dashboard)))
    }

    public func save(_ dashboard: Dashboard, id: String, replacing expected: DashboardRevision?) async throws
        -> DashboardRevision
    {
        let revision = DashboardRevision(DashboardFile.encode(dashboard))
        try state.withLock { dashboards throws(DashboardFileChanged) in
            if let expected, dashboards[id].map(DashboardFile.encode) != expected.bytes { throw DashboardFileChanged() }
            dashboards[id] = dashboard
        }
        return revision
    }

    public func create(_ dashboard: Dashboard) async throws -> String {
        state.withLock { dashboards in
            let id = DashboardNaming.uniqueID(for: dashboard.title, existing: Set(dashboards.keys))
            dashboards[id] = dashboard
            return id
        }
    }

    public func delete(_ id: String) async throws {
        state.withLock { _ = $0.removeValue(forKey: id) }
    }
}
