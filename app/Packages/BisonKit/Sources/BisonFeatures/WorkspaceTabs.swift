import BisonDomain
import Foundation
import os

/// What a collection shows; each is a row under the collection in the sidebar.
nonisolated public enum CollectionSection: String, CaseIterable, Hashable, Codable, Sendable {
    case documents, aggregation, indexes

    public var title: String {
        switch self {
        case .documents: String(localized: "common.documents", defaultValue: "Documents")
        case .aggregation: String(localized: "workspaceTabs.aggregation", defaultValue: "Aggregation")
        case .indexes: String(localized: "common.indexes", defaultValue: "Indexes")
        }
    }
}

/// An in-app tab (UI-03). Each tab keeps its own working state (paging now; query text from M3).
nonisolated public struct WorkspaceTab: Identifiable, Hashable, Codable, Sendable {
    public enum Kind: Hashable, Codable, Sendable {
        case collection(connection: UUID, database: String, collection: String)
    }

    public let id: UUID
    public var kind: Kind
    /// Query text to restore, keyed by field (filter, sort, …). Results are never persisted.
    public var queryText: [String: String]
    public var section: CollectionSection
    /// The aggregation pipeline text to restore.
    public var pipelineText: String

    public init(
        id: UUID = UUID(), kind: Kind, queryText: [String: String] = [:], section: CollectionSection = .documents,
        pipelineText: String = ""
    ) {
        self.id = id
        self.kind = kind
        self.queryText = queryText
        self.section = section
        self.pipelineText = pipelineText
    }

    enum CodingKeys: String, CodingKey { case id, kind, queryText, section, pipelineText }

    /// Tabs saved by older builds have no section or pipeline: default them.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        kind = try container.decode(Kind.self, forKey: .kind)
        queryText = try container.decodeIfPresent([String: String].self, forKey: .queryText) ?? [:]
        section = try container.decodeIfPresent(CollectionSection.self, forKey: .section) ?? .documents
        pipelineText = try container.decodeIfPresent(String.self, forKey: .pipelineText) ?? ""
    }

    public var connectionID: UUID {
        switch kind {
        case .collection(let connection, _, _): connection
        }
    }

    public var namespace: MongoNamespace {
        switch kind {
        case .collection(_, let database, let collection):
            MongoNamespace(database: database, collection: collection)
        }
    }

    public var title: String { namespace.collection }

    /// The sidebar row this tab corresponds to: its current section under the collection.
    public var selection: SidebarSelection {
        switch kind {
        case .collection(let connection, let database, let collection):
            .section(connection, database: database, collection: collection, section)
        }
    }
}

/// Saved tabs for relaunch.
nonisolated public struct WorkspaceState: Codable, Hashable, Sendable {
    public var tabs: [WorkspaceTab]
    public var activeTabID: UUID?

    public init(tabs: [WorkspaceTab] = [], activeTabID: UUID? = nil) {
        self.tabs = tabs
        self.activeTabID = activeTabID
    }
}

/// Where tabs are saved between launches.
nonisolated public protocol WorkspaceStateStore: Sendable {
    func load() -> WorkspaceState
    func save(_ state: WorkspaceState)
}

/// Keeps state in memory (demo mode, previews, tests).
nonisolated public final class InMemoryWorkspaceStateStore: WorkspaceStateStore, @unchecked Sendable {
    // Guarded by `lock`.
    private var state: WorkspaceState
    private let lock = NSLock()

    public init(_ state: WorkspaceState = WorkspaceState()) { self.state = state }

    public func load() -> WorkspaceState { lock.withLock { state } }
    public func save(_ state: WorkspaceState) { lock.withLock { self.state = state } }
}

/// A JSON file in the data directory. Writes happen off the main thread, in order; reads happen once at launch.
nonisolated public final class FileWorkspaceStateStore: WorkspaceStateStore {
    private let url: URL
    private let queue = DispatchQueue(label: "app.tallhorn.workspace-state", qos: .utility)
    private static let logger = Logger(subsystem: "app.tallhorn.features", category: "workspace-state")

    public init(url: URL) { self.url = url }

    public func load() -> WorkspaceState {
        guard let data = try? Data(contentsOf: url) else { return WorkspaceState() }
        do {
            return try JSONDecoder().decode(WorkspaceState.self, from: data)
        } catch {
            Self.logger.error("Ignoring unreadable workspace state: \(String(describing: error), privacy: .private)")
            return WorkspaceState()
        }
    }

    public func save(_ state: WorkspaceState) {
        let url = url
        queue.async {
            do {
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(state).write(to: url, options: .atomic)
            } catch {
                Self.logger.error("Couldn't save workspace state: \(String(describing: error), privacy: .private)")
            }
        }
    }

    /// Waits for pending writes (tests).
    public func flush() {
        queue.sync {}
    }
}
