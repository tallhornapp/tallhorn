import BisonDomain
import Foundation
import OSLog
import Observation
import SuiteCore
import SuiteSSH
import Synchronization

/// What the sidebar has selected. Drives the detail pane.
public enum SidebarSelection: Hashable, Sendable {
    case connection(UUID)
    case database(UUID, String)
    /// A collection row: shows the collection in the section it was last left in.
    case collection(UUID, database: String, name: String)
    /// One of a collection's section rows (Documents, Aggregation, Indexes) under it in the sidebar.
    case section(UUID, database: String, collection: String, CollectionSection)
    /// The Query Builder row at the top of the sidebar (QRY-09).
    case queryBuilder
    /// A dashboard in the sidebar's Dashboards section, by its id (file name) (DSH-01).
    case dashboard(String)

    /// The connection the selection belongs to; nil for the Query Builder and dashboards.
    public var connectionID: UUID? {
        switch self {
        case .connection(let id), .database(let id, _), .collection(let id, _, _), .section(let id, _, _, _): id
        case .queryBuilder, .dashboard: nil
        }
    }

    /// The collection this selection shows, if any.
    public var collectionKind: WorkspaceTab.Kind? {
        switch self {
        case .connection, .database, .queryBuilder, .dashboard: nil
        case .collection(let id, let database, let name), .section(let id, let database, let name, _):
            .collection(connection: id, database: database, collection: name)
        }
    }
}

/// One connection in the sidebar, with its lazily loaded databases.
public struct ConnectionNode: Identifiable, Sendable {
    public enum State: Sendable, Equatable {
        case disconnected, connecting, connected
        case failed(Problem)
    }

    public var profile: ConnectionProfile
    public var state: State = .disconnected
    public var databases: [DatabaseNode] = []
    /// While connected through SSH (CONN-16): whether the tunnel is up or restarting after a drop.
    public var tunnel: SSHTunnelStatus?
    /// With a failed `state`, when it failed at the SSH tunnel (CONN-16): agents then hear only that (MCP-36).
    public var sshFailure: SSHTunnelFailure.Reason?
    /// With a failed `state`, when a file its connection string names (its CA file or client certificate) couldn't be
    /// opened (CONN-04): agents then hear only that, never the file's name or path (MCP-36).
    public var fileFailure = false
    /// With a failed `state`, when the server refused to sign in: agents then hear only that, never the connection
    /// string's authentication database or mechanism (MCP-36).
    public var signInFailure = false
    /// While `connecting`: when the attempt started, for the elapsed time beside Cancel (QA F-M2-1).
    public var connectingSince: Date?
    /// While `connected`: no server can be reached now. The driver keeps trying and the connection comes back by
    /// itself; meanwhile the sidebar says so instead of "Connected" (QA F-M18-2).
    public var isUnreachable = false
    public var id: UUID { profile.id }
}

/// A question about an SSH server's host key, waiting for the user (CONN-16). Connecting never goes on with a key no
/// one trusted: it waits for this answer. Only connects the user started ask (`ConnectInitiator.mayAskUser`).
public struct HostKeyPrompt: Identifiable, Hashable, Sendable {
    /// Where a question shows. Each place shows only its own: a question never appears over something else the user
    /// is doing, where they'd take it for that thing's.
    public enum Surface: Hashable, Sendable {
        /// The main window: connecting from the sidebar, the Query Builder, a dashboard.
        case mainWindow
        /// A sheet over the main window, by its model's id: the connection editor (its Test Connection) or the widget
        /// builder. The window can't show another sheet over it, so the sheet asks itself.
        case sheet(UUID)
    }

    public let id: UUID
    /// The connection it's for, by name.
    public let connection: String
    public let key: SSHHostKeyRecord
    /// A key trusted before for another server or port (the settings changed since): the question says so.
    public let previous: SSHHostKeyRecord?
    public let surface: Surface

    public init(
        id: UUID = UUID(), connection: String, key: SSHHostKeyRecord, previous: SSHHostKeyRecord? = nil,
        surface: Surface
    ) {
        self.id = id
        self.connection = connection
        self.key = key
        self.previous = previous
        self.surface = surface
    }
}

extension ConnectInitiator {
    /// Where this connect's question about a new host key shows; nil for a connect that may not ask.
    nonisolated var questionSurface: HostKeyPrompt.Surface? {
        switch self {
        case .user: .mainWindow
        case .userInSheet(let id): .sheet(id)
        case .background, .agent, .link: nil
        }
    }
}

/// Why a tunnel refused a host key without asking anyone, so the failure says that rather than "not trusted".
private nonisolated final class HostKeyRefusal: Sendable {
    enum Reason: Sendable {
        /// The trusted key can't be read: Bison never asks as if it had never connected.
        case unreadableTrustedKey
        /// The connect may not ask (an agent's, a link's, a background refresh).
        case mayNotAsk
    }

    private let reason = Mutex<Reason?>(nil)

    var value: Reason? { reason.withLock { $0 } }
    func record(_ value: Reason) { reason.withLock { $0 = value } }

    /// Whether a key that no trusted one matches is refused without asking anyone (recording why).
    func refuses(for settings: SSHSettings, initiator: ConnectInitiator) -> Bool {
        if settings.hasUnreadableTrustedHostKey {
            record(.unreadableTrustedKey)
            return true
        }
        guard initiator.mayAskUser else {
            record(.mayNotAsk)
            return true
        }
        return false
    }
}

/// A sidebar section: a folder (or the top level) and its connections.
public struct ConnectionGroup: Identifiable, Sendable {
    public var folder: String?
    public var connections: [ConnectionNode]
    public var id: String { folder ?? "" }
}

/// One database in the sidebar, with its lazily loaded collections.
public struct DatabaseNode: Identifiable, Sendable {
    public var info: DatabaseInfo
    public var collections: Loadable<[CollectionInfo]> = .idle
    public var id: String { info.name }
}

/// The main window's state: the connections sidebar (UI-01/02/05), selection and the New Connection sheet.
///
/// Connecting is lazy: expanding a connection connects and lists databases; expanding a database lists
/// its collections (once, until refreshed).
@Observable
public final class WorkspaceModel {
    public private(set) var connections: [ConnectionNode]
    /// The sidebar selection. Choosing a collection (or one of its sections) shows its saved state; choosing a
    /// connection or database shows its summary instead.
    public var selection: SidebarSelection? {
        didSet {
            guard selection != oldValue else { return }
            selectionInitiator = ConnectInitiator.current
            if let kind = selection?.collectionKind {
                if activeTab?.kind != kind { openTab(kind) }
                expandedCollections.insert(kind)
                reveal(kind)
                if case .section(_, _, _, let section) = selection, let id = activeTabID {
                    setSection(section, for: id)
                } else if let tab = activeTab {
                    // A collection row shows its last section, and the sidebar highlights that section's row.
                    // (Assigning inside didSet doesn't re-enter it.)
                    selection = tab.selection
                }
            } else {
                activeTabID = nil
            }
        }
    }
    /// Who made the current selection: what the window does about it (a dashboard it opens connects its widgets) is
    /// on their behalf, so an agent's selection never gets a host-key question asked (CONN-16).
    public private(set) var selectionInitiator = ConnectInitiator.user
    /// Collections the user has visited, most recent first (UI-03). There's no tab strip: each "tab" keeps a
    /// collection's working state so choosing it again in the sidebar restores it, and the first few are Recents.
    public private(set) var tabs: [WorkspaceTab] = []
    /// Collections whose section rows are showing in the sidebar.
    public var expandedCollections: Set<WorkspaceTab.Kind> = []

    /// Shows or hides a collection's section rows in the sidebar.
    public func setExpanded(_ expanded: Bool, collection kind: WorkspaceTab.Kind) {
        if expanded {
            expandedCollections.insert(kind)
        } else {
            expandedCollections.remove(kind)
        }
    }

    /// Raised to move keyboard focus into the detail pane (Tab from the sidebar, QA F-M16-1): panes without a model of
    /// their own here (the Query Builder, overviews) watch it.
    public private(set) var detailFocusRequest = 0
    /// Raised to move keyboard focus to the sidebar (Query ▸ Go to Sidebar).
    public private(set) var sidebarFocusRequest = 0

    /// Moves keyboard focus into the pane on screen: a collection's query (its filter, or its pipeline), the Query
    /// Builder's editor or an overview's filter. Returns false when the pane on screen has nothing to take it (Indexes,
    /// a dashboard, a connection that isn't open), so Tab can go on to the sidebar's own controls (QA review R5).
    @discardableResult
    public func focusDetail() -> Bool {
        switch selection {
        case .queryBuilder?:
            break
        case .connection(let id)?:
            guard node(id)?.state == .connected else { return false }
        case .database(let id, _)?:
            guard sessions[id] != nil else { return false }
        case .collection?, .section?:
            guard let tab = activeTab else { return false }
            switch tab.section {
            case .documents:
                guard let model = documents(for: tab) else { return false }
                model.focusFilter()
            case .aggregation:
                guard let model = aggregation(for: tab) else { return false }
                model.focusEditor()
            case .indexes:
                return false
            }
        case .dashboard?, nil:
            return false
        }
        detailFocusRequest += 1
        return true
    }

    public func focusSidebar() { sidebarFocusRequest += 1 }

    /// Opens the selected collection's connection and database in the sidebar, so the row it selects is on screen
    /// (Recents, a restored session, an agent's or a link's selection: QA F-M4-2). Never connects: a connection that
    /// isn't open is revealed once it is (`open`). The database's collections load when its row shows them.
    private func reveal(_ kind: WorkspaceTab.Kind) {
        guard case .collection(let connection, let database, _) = kind, sessions[connection] != nil else { return }
        expandedConnections.insert(connection)
        expandedDatabases.insert(DatabaseKey(connection, database))
    }
    /// The tab shown in the detail pane; nil while a connection or database is selected.
    public private(set) var activeTabID: UUID?
    public var filterText = ""
    public var expandedConnections: Set<UUID> = []
    public var expandedDatabases: Set<DatabaseKey> = []
    /// The time now, for when a connect starts (snapshot tests fix it, so the elapsed time they show doesn't depend on
    /// how busy the machine is).
    public var now: () -> Date = Date.init
    /// The open connection editor sheet (new or edit), if any. Once it's gone, so is its test, and with it any
    /// question about a host key that only it could show.
    public var editor: ConnectionEditorModel? {
        didSet {
            guard let old = oldValue, old !== editor else { return }
            old.cancelTest()
            withdrawHostKeyQuestions(on: .sheet(old.id))
        }
    }
    /// The connection waiting for delete confirmation.
    /// Called after a connection is deleted, so other stores (saved queries) can forget it.
    public var connectionDeleted: (@MainActor (UUID) async -> Void)?
    public var pendingDeletion: UUID?
    /// A `tallhorn://query` or `tallhorn://pipeline` link waiting for the user to confirm the prefill (MCP-15).
    public var pendingLink: PendingLink?
    /// A failure to save, delete or load saved connections, shown as an alert.
    public var problem: Problem?
    /// Told when a connection closes (Disconnect, delete, a tunnel that gave up), so what still uses its client stops.
    private var disconnectObservers: [@MainActor (UUID) -> Void] = []

    public func observeDisconnects(_ observer: @escaping @MainActor (UUID) -> Void) {
        disconnectObservers.append(observer)
    }

    public struct DatabaseKey: Hashable, Sendable {
        public let connection: UUID
        public let database: String
        public init(_ connection: UUID, _ database: String) {
            self.connection = connection
            self.database = database
        }
    }

    private let connector: any DatabaseConnector
    /// The connection attempt under way per connection. Its token tells whether it's still wanted when it finishes:
    /// disconnecting or editing replaces or removes it, and a stale attempt closes what it opened.
    private var attempts: [UUID: Attempt] = [:]
    private let repository: (any ConnectionRepository)?
    private let fileAccess: any ConnectionFileAccess
    /// Opens SSH tunnels for connections that go through one (CONN-16).
    private let tunnels: any SSHTunnelOpener
    /// Open connections: each client with the attempt that opened it, the file access it holds, and its tunnel.
    private var sessions: [UUID: Session] = [:]
    /// SSH secrets of connections in a workspace that saves nothing (demo, previews); otherwise the Keychain has them.
    private var unsavedSSHSecrets: [UUID: SSHSecrets] = [:]
    /// Host-key questions waiting for the user, first come first.
    public private(set) var hostKeyPrompts: [HostKeyPrompt] = []
    private var hostKeyAnswers: [UUID: CheckedContinuation<Bool, Never>] = [:]
    /// Connections being deleted: `confirmDelete` awaits before it's done, and meanwhile nothing may connect them or
    /// save them again (a save would put the deleted connection back).
    private var deleting: Set<UUID> = []

    /// Collection listings under way, per database: every caller waits for the same one.
    private var collectionLoads: [DatabaseKey: CollectionLoad] = [:]

    private struct CollectionLoad {
        let token: UUID
        /// The session it lists for: a listing for a client that's gone isn't joined.
        let session: UUID
        let task: Task<Void, Never>
    }

    private struct Attempt {
        let token: UUID
        let task: Task<Void, Never>
        /// Who started it: whether it may ask about a new SSH host key.
        let initiator: ConnectInitiator
    }

    private struct Session {
        let token: UUID
        let client: any DatabaseClient
        let files: ConnectionFileGrant
        let tunnel: (any SSHTunnelSession)?
        /// Follows the tunnel's status into the connection's state.
        let monitor: Task<Void, Never>?
        /// Follows whether the server can be reached.
        let reachability: Task<Void, Never>?
    }

    private static let logger = Logger(subsystem: "app.tallhorn.features", category: "workspace")
    /// Documents state per tab, so two tabs on the same collection page independently.
    private var documentModels: [UUID: DocumentsModel] = [:]
    private let stateStore: any WorkspaceStateStore
    /// Where executed queries are recorded (QRY-04); nil keeps no history.
    public let history: (any QueryHistoryStore)?
    private var historyModels: [UUID: QueryHistoryModel] = [:]
    private var aggregationModels: [UUID: AggregationModel] = [:]
    private var indexesModels: [UUID: IndexesModel] = [:]
    private var overviewModels: [DatabaseKey: DatabaseOverviewModel] = [:]
    private var connectionOverviews: [UUID: ConnectionOverviewModel] = [:]
    /// Current defaults for new Documents views (read when a tab first loads).
    public var queryDefaults: () -> QueryDefaults = { QueryDefaults(defaults: .standard) }

    /// - Parameters:
    ///   - repository: where connections are saved; nil keeps them in memory only (previews, demo).
    ///   - fileAccess: opens the files connections read: CA and certificate files, SSH keys and configs
    ///     (security-scoped bookmarks).
    ///   - tunnels: opens SSH tunnels (CONN-16); without one, connections that use SSH fail with an explanation.
    public init(
        connections: [ConnectionProfile] = [], connector: any DatabaseConnector,
        repository: (any ConnectionRepository)? = nil,
        stateStore: any WorkspaceStateStore = InMemoryWorkspaceStateStore(),
        history: (any QueryHistoryStore)? = nil, problem: Problem? = nil,
        fileAccess: any ConnectionFileAccess = SecurityScopedConnectionFiles(),
        tunnels: any SSHTunnelOpener = UnavailableSSHTunnels()
    ) {
        self.history = history
        self.connections = connections.map { ConnectionNode(profile: $0) }
        self.connector = connector
        self.repository = repository
        self.fileAccess = fileAccess
        self.tunnels = tunnels
        self.stateStore = stateStore
        self.problem = problem
        restoreTabs()
    }

    // MARK: Queries

    public var hasNoConnections: Bool { connections.isEmpty }

    public func node(_ id: UUID) -> ConnectionNode? { connections.first { $0.id == id } }

    /// Whether the filter narrows the sidebar (blank text doesn't).
    public var isFiltering: Bool { !filterText.trimmingCharacters(in: .whitespaces).isEmpty }

    /// Whether `selection`'s row is in the sidebar now: its connection, database and collection open and their
    /// contents loaded. The sidebar scrolls to a selection once its row is there, as a selection made elsewhere (an
    /// agent, Recents after a relaunch) can come before its database has listed its collections.
    public func isListed(_ selection: SidebarSelection) -> Bool {
        switch selection {
        case .queryBuilder, .dashboard:
            return true
        case .connection(let id):
            return node(id) != nil
        case .database(let id, let database):
            return databaseNode(database, connection: id) != nil
        case .collection(let id, let database, let name):
            guard let node = databaseNode(database, connection: id), isExpanded(node, connection: id),
                case .loaded(let collections) = node.collections
            else { return false }
            return collections.contains { $0.name == name }
        case .section(let id, let database, let collection, _):
            return isListed(.collection(id, database: database, name: collection))
                && expandedCollections.contains(.collection(connection: id, database: database, collection: collection))
        }
    }

    /// A database listed under its open connection.
    private func databaseNode(_ name: String, connection id: UUID) -> DatabaseNode? {
        guard expandedConnections.contains(id) || isFiltering else { return nil }
        return node(id)?.databases.first { $0.info.name == name }
    }

    /// Whether a database shows its collections in the sidebar: when the user expanded it, or while filtering if its
    /// collections are loaded. Nothing loads an unexpanded database's collections, so forcing one open would show a
    /// spinner that never finishes.
    public func isExpanded(_ database: DatabaseNode, connection id: UUID) -> Bool {
        if expandedDatabases.contains(DatabaseKey(id, database.info.name)) { return true }
        guard isFiltering, case .loaded = database.collections else { return false }
        return true
    }

    /// Connections (and their loaded databases/collections) matching `filterText`. A connection is shown when
    /// its name or host matches, or when any loaded database/collection below it matches.
    public var visibleConnections: [ConnectionNode] {
        let query = filterText.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return connections }
        return connections.compactMap { node in
            if node.profile.name.localizedStandardContains(query)
                || node.profile.displayHost.localizedStandardContains(query)
            {
                return node
            }
            var filtered = node
            filtered.databases = node.databases.compactMap { db in
                if db.info.name.localizedStandardContains(query) { return db }
                guard case .loaded(let collections) = db.collections else { return nil }
                let matches = collections.filter { $0.name.localizedStandardContains(query) }
                guard !matches.isEmpty else { return nil }
                var narrowed = db
                narrowed.collections = .loaded(matches)
                return narrowed
            }
            return filtered.databases.isEmpty ? nil : filtered
        }
    }

    /// Visible connections grouped for the sidebar (CONN-08): connections without a folder first, then folders
    /// in name order. Empty groups are omitted.
    public var connectionGroups: [ConnectionGroup] {
        let visible = visibleConnections
        var groups: [ConnectionGroup] = []
        let unfiled = visible.filter { $0.profile.folder == nil }
        // No connections at all keeps the (empty) Connections heading; a filter that matches nothing shows none (the
        // sidebar says "No Results" instead, QA F-M4-4).
        if !unfiled.isEmpty || (visible.isEmpty && !isFiltering) {
            groups.append(ConnectionGroup(folder: nil, connections: unfiled))
        }
        let folders = Set(visible.compactMap(\.profile.folder)).sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        }
        for folder in folders {
            groups.append(ConnectionGroup(folder: folder, connections: visible.filter { $0.profile.folder == folder }))
        }
        return groups
    }

    /// Folder names in use, for the editor's suggestions.
    public var folders: [String] {
        Set(connections.compactMap(\.profile.folder)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// Opens a copy of a connection in the editor as a new connection (same settings, password, secret options, files,
    /// SSH tunnel and SSH secrets).
    public func beginDuplicate(_ id: UUID) {
        guard let node = node(id) else { return }
        var uri = (try? MongoURI(parsing: node.profile.uri)) ?? MongoURI()
        if uri.password == nil, let saved = try? repository?.password(for: id) {
            uri.password = saved.removingPercentEncoding ?? saved
        }
        // Masked secret options stay masked in the editor; saving the copy fills them in from this connection. The SSH
        // secrets go in as typed, so the copy saves them under its own Keychain items.
        let sshSecrets = node.profile.ssh == nil ? SSHSecrets() : (try? savedSSHSecrets(for: id)) ?? SSHSecrets()
        let editor = ConnectionEditorModel(
            uri: uri, secretOptionsSource: id, fileBookmarks: node.profile.fileBookmarks, ssh: node.profile.ssh,
            sshSecrets: sshSecrets)
        editor.name = String(localized: "workspace.copy", defaultValue: "\(node.profile.name) Copy")
        editor.environment = node.profile.environment
        editor.folder = node.profile.folder ?? ""
        editor.color = node.profile.color
        editor.isReadOnly = node.profile.isReadOnly
        self.editor = editor
        Task { await loadEditorSSHConfig() }
    }

    // MARK: Connections

    public func beginNewConnection() {
        editor = ConnectionEditorModel()
    }

    /// Opens the editor for a saved connection, with its saved password and SSH secrets.
    public func beginEditing(_ id: UUID) {
        guard let node = node(id) else { return }
        let password: String?
        var sshSecrets = SSHSecrets()
        do {
            let saved = try repository?.password(for: id)
            if node.profile.ssh != nil { sshSecrets = try savedSSHSecrets(for: id) }
            password = saved
        } catch {
            problem = Problem(
                title: String(
                    localized: "workspace.couldntReadTheSaved", defaultValue: "Couldn't read the saved password"),
                message: String(
                    localized: "workspace.youCanEnterIt", defaultValue: "You can enter it again in the editor."),
                details: String(describing: error))
            password = nil
        }
        editor = ConnectionEditorModel(editing: node.profile, password: password, sshSecrets: sshSecrets)
        Task { await loadEditorSSHConfig() }
    }

    /// A connection's saved SSH password and passphrase: from the Keychain, or kept in memory when nothing is saved.
    private func savedSSHSecrets(for id: UUID) throws -> SSHSecrets {
        guard let repository else { return unsavedSSHSecrets[id] ?? SSHSecrets() }
        return try repository.sshSecrets(for: id)
    }

    public func cancelEditor() {
        editor?.cancelTest()
        editor = nil
    }

    /// Saves the editor's connection (adding or updating it), selects it and closes the sheet.
    /// Returns false if the form is invalid or saving failed.
    @discardableResult
    public func commitEditor() async -> Bool {
        guard let editor, let made = editor.makeProfile() else { return false }
        var profile = made.profile
        let password = made.password
        switch editor.mode {
        case .new:
            // A copy's masked secret options get the original's values, saved in the copy's own Keychain items.
            if let source = editor.secretOptionsSource, let repository,
                !ConnectionString.maskedSecretKeys(in: profile.uri).isEmpty
            {
                do {
                    profile.uri = try repository.resolvingSecretOptions(in: profile.uri, savedFor: source)
                } catch {
                    problem = Problem(
                        title: String(
                            localized: "workspace.couldntSave", defaultValue: "Couldn't save “\(profile.name)”"),
                        message: String(
                            localized: "workspace.couldntReadCopiedSecrets",
                            defaultValue: "The secrets saved for the connection being copied couldn't be read."),
                        details: String(describing: error))
                    return false
                }
            }
            guard add(profile, password: password, ssh: editor.sshSecretChanges) else { return false }
        case .edit(let id):
            // A host key trusted while the editor was open (say, an agent opened the connection) stays trusted,
            // unless the editor forgot it on purpose.
            if editor.ssh.trustedHostKey == editor.trustedHostKeyWhenOpened, profile.ssh != nil,
                let current = node(id)?.profile.ssh?.trustedHostKey
            {
                profile.ssh?.trust(current)
            }
            guard await update(profile, password: password, ssh: editor.sshSecretChanges) else { return false }
        }
        editor.cancelTest()
        self.editor = nil
        selection = selection?.connectionID == profile.id ? selection : .connection(profile.id)
        return true
    }

    /// "Test Connection" in the open editor, through this workspace's connector: with the saved values of masked
    /// secret options, the files it reads open for the test, and its SSH tunnel's steps first (CONN-16).
    public func testEditorConnection() async {
        guard let editor else { return }
        let source = editor.secretOptionsSource
        await editor.runTest(using: connector) { [repository, fileAccess] profile, report in
            var profile = profile
            if let source, let repository, !ConnectionString.maskedSecretKeys(in: profile.uri).isEmpty {
                profile.uri = try repository.resolvingSecretOptions(in: profile.uri, savedFor: source)
            }
            let files: ConnectionFileGrant
            do {
                files = try await fileAccess.open(profile)
            } catch let failure as SSHTunnelFailure {
                // The tunnel's key or config file: its steps come first, so it's the first one that fails.
                report(ConnectionTestStep(.sshServer, .failed(failure.problem)))
                ConnectionTestStep.notReached(after: .sshServer).forEach(report)
                throw ConnectionEditorModel.TestStopped()
            }
            profile.uri = files.uri
            guard let settings = files.current(profile.ssh) else {
                return ConnectionEditorModel.PreparedTest(profile: profile, finish: { files.release() })
            }
            let tunnel: any SSHTunnelSession
            do {
                tunnel = try await self.openTestTunnel(settings, profile: profile, editor: editor, report: report)
            } catch {
                files.release()
                throw error
            }
            profile.ssh = settings
            profile.ssh?.forwardedPort = tunnel.localPort
            return ConnectionEditorModel.PreparedTest(
                profile: profile,
                finish: {
                    // The editor calls this once the test has closed every pool it opened (cancelled or not): only
                    // then may the tunnel free its port (ARCHITECTURE §4.4), and the files go after it.
                    await tunnel.stop()
                    files.release()
                })
        }
    }

    /// Opens the tunnel Test Connection goes through, reporting its steps in order. A host key no one trusted is asked
    /// about over the editor (only there: it's the editor's question), and the editor saves it once trusted.
    /// Throws `TestStopped` when the tunnel fails: its steps say why, a failed one always among them.
    private func openTestTunnel(
        _ settings: SSHSettings, profile: ConnectionProfile, editor: ConnectionEditorModel,
        report: @escaping @MainActor (ConnectionTestStep) -> Void
    ) async throws -> any SSHTunnelSession {
        // The editor tests only a connection string a tunnel can carry (`canTest`).
        let target = try SSHForwarding.target(of: profile.uri)
        // Steps arrive on the tunnel's threads; a stream keeps them in the order they happened.
        let (steps, sink) = AsyncStream<ConnectionTestStep>.makeStream()
        let relay = Task {
            var failed = false
            for await step in steps {
                failed = failed || step.isFailure
                report(step)
            }
            return failed
        }
        let name = editor.name.isEmpty ? profile.displayHost : editor.name
        let surface = HostKeyPrompt.Surface.sheet(editor.id)
        let refusal = HostKeyRefusal()
        let request = SSHTunnelRequest(
            settings: settings, secret: editor.testSSHSecret, target: target,
            trust: { [weak self, weak editor] key in
                guard !refusal.refuses(for: settings, initiator: .user), let self,
                    await self.askToTrust(
                        key, connection: name, surface: surface, previous: settings.previousHostKey(for: key))
                else { return false }
                await editor?.trustHostKey(key)
                return true
            })
        let result: Result<any SSHTunnelSession, any Error>
        do {
            result = .success(try await tunnels.open(request, report: { sink.yield($0) }))
        } catch {
            result = .failure(error)
        }
        sink.finish()
        let reportedFailure = await relay.value
        switch result {
        case .success(let tunnel):
            return tunnel
        case .failure(let error):
            if refusal.value == .unreadableTrustedKey {
                // In place of "not trusted": the saved key, not the server's, is what's wrong.
                report(ConnectionTestStep(.sshHostKey, .failed(SSHTunnelFailure.unreadableTrustedKey)))
            } else if !reportedFailure {
                // Every opener reports where it failed; one that didn't still never leaves the test silent.
                report(ConnectionTestStep(.sshServer, .failed(Problem.unexpected(error))))
                ConnectionTestStep.notReached(after: .sshServer).forEach(report)
            }
            throw ConnectionEditorModel.TestStopped()
        }
    }

    /// A file chosen for the SSH tunnel in the editor's file panel (CONN-16): kept with a bookmark, so Bison can read it
    /// again after relaunch. A config file is read for the notes about it.
    public func chooseEditorSSHFile(_ file: ConnectionEditorModel.SSHFile, _ result: Result<URL, any Error>) async {
        guard case .success(let url) = result, let editor else { return }
        let bookmark: Data?
        do {
            bookmark = try await fileAccess.bookmark(for: url)
        } catch {
            // Still named: outside the sandbox the path is enough, and connecting explains when it isn't.
            Self.logger.error("Couldn't bookmark an SSH file: \(String(describing: error), privacy: .private)")
            bookmark = nil
        }
        editor.setSSHFile(file, path: url.path, bookmark: bookmark)
        if file == .config { await loadEditorSSHConfig() }
    }

    /// Reads the editor's SSH config file, through its bookmark as connecting would, so the editor can say what in it
    /// Bison doesn't follow (CONN-16). A file that can't be read gets no notes: connecting explains it.
    public func loadEditorSSHConfig() async {
        guard let editor, let path = editor.ssh.configFilePath else { return }
        let probe = ConnectionProfile(
            name: "", uri: "mongodb://localhost", fileBookmarks: editor.fileBookmarks.filter { $0.key == path },
            ssh: SSHSettings(host: "", configFilePath: path))
        var text: String?
        if let grant = try? await fileAccess.open(probe) {
            text = await Self.readSSHConfig(at: grant.current(probe.ssh)?.configFilePath ?? path)
            grant.release()
        }
        // The editor (or the file it names) may have changed meanwhile: the text is for this one only.
        guard self.editor === editor, editor.ssh.configFilePath == path else { return }
        editor.setSSHConfig(text.map(SSHConfigFile.init(parsing:)))
    }

    /// A config file is a few KB of text; anything bigger isn't one (connecting refuses it too).
    nonisolated private static let maxSSHConfigBytes = 256 * 1024

    /// The text of a config file (file system work: off the main actor).
    @concurrent
    nonisolated private static func readSSHConfig(at path: String) async -> String? {
        let url = URL(fileURLWithPath: path)
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        guard size <= maxSSHConfigBytes, let data = try? Data(contentsOf: url) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// A file chosen in the editor's file panel (CONN-04): named in the connection string, with a bookmark so Bison
    /// can open it again after relaunch.
    public func chooseEditorFile(_ file: ConnectionFile, _ result: Result<URL, any Error>) async {
        guard case .success(let url) = result, let editor else { return }
        let bookmark: Data?
        do {
            bookmark = try await fileAccess.bookmark(for: url)
        } catch {
            // Still named: outside the sandbox the path is enough, and connecting explains when it isn't.
            Self.logger.error("Couldn't bookmark a connection file: \(String(describing: error), privacy: .private)")
            bookmark = nil
        }
        editor.setFile(file, path: url.path, bookmark: bookmark)
    }

    /// Saves (when persistent) and shows a new connection. The in-memory copy keeps only the
    /// credential-free template; the password lives in the Keychain.
    @discardableResult
    public func add(_ profile: ConnectionProfile, password: PasswordChange = .keep, ssh: SSHSecretChanges = .keep)
        -> Bool
    {
        var shown = profile
        if let repository {
            do {
                try repository.save(profile, password: password, ssh: ssh)
            } catch {
                problem = Problem(
                    title: String(localized: "workspace.couldntSave", defaultValue: "Couldn't save “\(profile.name)”"),
                    message: String(
                        localized: "workspace.theConnectionWasntAdded", defaultValue: "The connection wasn't added."),
                    details: String(describing: error))
                return false
            }
            shown.uri = ConnectionString.storedTemplate(from: profile.uri)
        } else {
            // Memory-only workspaces (demo, previews) keep the password in the profile's URI.
            if case .set(let secret) = password {
                shown.uri = ConnectionString.insertingPassword(secret, into: profile.uri)
            }
            rememberUnsaved(ssh, for: profile)
        }
        connections.append(ConnectionNode(profile: shown))
        return true
    }

    /// Keeps SSH secrets in memory for a workspace that saves nothing, as the repository would keep them.
    private func rememberUnsaved(_ changes: SSHSecretChanges, for profile: ConnectionProfile) {
        var secrets = unsavedSSHSecrets[profile.id] ?? SSHSecrets()
        func apply(_ change: PasswordChange, to secret: inout String?) {
            switch change {
            case .keep: break
            case .set(let value): secret = value
            case .remove: secret = nil
            }
        }
        apply(changes.password, to: &secrets.password)
        apply(changes.passphrase, to: &secrets.passphrase)
        unsavedSSHSecrets[profile.id] = profile.ssh == nil ? nil : secrets
    }

    /// Saves changes to an existing connection. If how to connect changed, an open connection is closed so the
    /// next expand uses the new settings.
    @discardableResult
    public func update(
        _ profile: ConnectionProfile, password: PasswordChange = .keep, ssh: SSHSecretChanges = .keep
    ) async -> Bool {
        // Being deleted: saving would put it back.
        guard !deleting.contains(profile.id), let index = index(of: profile.id) else { return false }
        let old = connections[index].profile
        var shown = profile
        if let repository {
            do {
                try repository.save(profile, password: password, ssh: ssh)
            } catch {
                problem = Problem(
                    title: String(localized: "workspace.couldntSave", defaultValue: "Couldn't save “\(profile.name)”"),
                    message: String(
                        localized: "workspace.yourChangesWerentSaved", defaultValue: "Your changes weren't saved."),
                    details: String(describing: error))
                return false
            }
            shown.uri = ConnectionString.storedTemplate(from: profile.uri)
        } else {
            let keptPassword = ConnectionString.extractingPassword(from: old.uri).password
            switch password {
            case .keep:
                shown.uri = keptPassword.map { ConnectionString.insertingPassword($0, into: shown.uri) } ?? shown.uri
            case .set(let secret): shown.uri = ConnectionString.insertingPassword(secret, into: shown.uri)
            case .remove: break
            }
            rememberUnsaved(ssh, for: profile)
        }
        // Safety flags are captured by the client (read-only wrapper) and by each open tab's models, so changing
        // them must reopen the connection too; otherwise open tabs would keep writing without the new guard.
        let safetyChanged = old.isReadOnly != shown.isReadOnly || old.environment != shown.environment
        // A changed tunnel (or its credentials) means another way in: the old tunnel and its client go.
        let tunnelChanged = old.ssh != shown.ssh || ssh != .keep
        let reconnect = old.uri != shown.uri || password != .keep || safetyChanged || tunnelChanged
        if let current = self.index(of: profile.id) { connections[current].profile = shown }
        // Disconnecting also stops an attempt still under way with the old settings.
        if reconnect, sessions[profile.id] != nil || node(profile.id)?.state != .disconnected {
            await disconnect(profile.id)
        }
        return true
    }

    // MARK: Deleting

    public func requestDelete(_ id: UUID) {
        pendingDeletion = id
    }

    public func cancelDelete() {
        pendingDeletion = nil
    }

    /// Disconnects, forgets the saved profile and password, and removes it from the sidebar.
    ///
    /// Takes the id explicitly: dismissing the confirmation dialog clears `pendingDeletion` *before* the
    /// button's async action runs, so the dialog must capture the id when the button is pressed.
    public func confirmDelete(_ id: UUID) async {
        if pendingDeletion == id { pendingDeletion = nil }
        // Marked before the first wait: until it's gone, nothing connects it or saves it again (`deleting`).
        guard let node = node(id), deleting.insert(id).inserted else { return }
        defer { deleting.remove(id) }
        await disconnect(id)
        do {
            try repository?.delete(id)
        } catch {
            problem = Problem(
                title: String(
                    localized: "workspace.couldntDelete", defaultValue: "Couldn't delete “\(node.profile.name)”"),
                message: String(
                    localized: "workspace.theConnectionIsStill", defaultValue: "The connection is still saved."),
                details: String(describing: error))
            return
        }
        unsavedSSHSecrets[id] = nil
        for tab in tabs where tab.connectionID == id { closeTab(tab.id) }
        try? await history?.clear(connection: id, namespace: nil, includingPinned: true)
        await connectionDeleted?(id)
        connections.removeAll { $0.id == id }
        if selection?.connectionID == id { selection = nil }
    }

    /// Connects (if needed) and lists databases, or joins the attempt already under way: callers (sidebar, agents,
    /// links) all see its outcome.
    ///
    /// `initiator` decides whether a new SSH host key may be asked about (CONN-16); by default, whoever is behind the
    /// current task (`ConnectInitiator.current`). An attempt that couldn't ask, and failed for that alone, is tried
    /// again for someone who may.
    public func connect(_ id: UUID, initiator: ConnectInitiator = .current) async {
        while let attempt = attempts[id] {
            await attempt.task.value
            guard initiator.mayAskUser, !attempt.initiator.mayAskUser, node(id)?.sshFailure == .hostKeyNotChecked
            else { return }
            if attempts[id]?.token == attempt.token { attempts[id] = nil }
        }
        guard !deleting.contains(id), let index = index(of: id), connections[index].state != .connected else {
            return
        }
        let token = UUID()
        let task = Task { await open(id, attempt: token, initiator: initiator) }
        attempts[id] = Attempt(token: token, task: task, initiator: initiator)
        await task.value
        if attempts[id]?.token == token { attempts[id] = nil }
    }

    /// Whether `token`'s attempt is still the one wanted for connection `id`.
    private func isCurrent(_ token: UUID, for id: UUID) -> Bool { attempts[id]?.token == token }

    private func open(_ id: UUID, attempt token: UUID, initiator: ConnectInitiator) async {
        guard let index = index(of: id) else { return }
        connections[index].state = .connecting
        connections[index].connectingSince = now()
        connections[index].tunnel = nil
        connections[index].sshFailure = nil
        connections[index].fileFailure = false
        connections[index].signInFailure = false
        var profile = connections[index].profile
        var client: (any DatabaseClient)?
        var files: ConnectionFileGrant?
        var tunnel: (any SSHTunnelSession)?
        do {
            if let repository { profile.uri = try repository.resolvedURI(for: profile) }
            // OpenSSL reads the CA and certificate files as the pool opens; under the sandbox only while they're
            // accessed through their bookmarks, so access starts first and lasts as long as the connection.
            let grant = try await openFiles(of: profile)
            files = grant
            profile.uri = grant.uri
            // Disconnected meanwhile: don't open sockets only to close them.
            try Task.checkCancellation()
            // CONN-16: through SSH, the tunnel opens first and MongoDB connects to its local port.
            tunnel = try await openTunnel(for: &profile, grant: grant, initiator: initiator)
            let opened = try await connector.connect(to: profile)
            // CONN-17: a read-only connection gets a client that refuses every write, whatever asks.
            let connected: any DatabaseClient = profile.isReadOnly ? ReadOnlyDatabaseClient(opened) : opened
            client = connected
            let databases = try await connected.listDatabases()
            // Disconnected, edited or deleted meanwhile: this client is for settings that are gone.
            guard isCurrent(token, for: id), let index = self.index(of: id) else {
                await connected.close()
                await tunnel?.stop()
                grant.release()
                return
            }
            sessions[id] = Session(
                token: token, client: connected, files: grant, tunnel: tunnel,
                monitor: watch(tunnel, for: id, token: token),
                reachability: watchReachability(of: connected, for: id, token: token))
            connections[index].databases = databases.map { DatabaseNode(info: $0) }
            connections[index].state = .connected
            connections[index].connectingSince = nil
            rememberFiles(grant, for: id)
            if let kind = selection?.collectionKind, case .collection(id, _, _) = kind { reveal(kind) }
        } catch {
            // A live client holds sockets and monitor threads: never drop one without closing it. Then the tunnel, so
            // its port stays taken until the client is gone.
            await client?.close()
            await tunnel?.stop()
            files?.release()
            guard isCurrent(token, for: id), let index = self.index(of: id) else { return }
            // The SSH tunnel's failures and the connection string's files are tagged: their problems name the user's
            // servers and files, and agents hear only what failed (MCP-36).
            let failure = error as? SSHTunnelFailure
            let fileFailure = error as? ConnectionFileFailure
            let signInFailure = error as? SignInFailure
            connections[index].state = .failed(
                failure?.problem ?? signInFailure?.problem ?? Problem.unexpected(fileFailure?.error ?? error))
            connections[index].connectingSince = nil
            connections[index].sshFailure = failure?.reason
            connections[index].fileFailure = fileFailure != nil
            connections[index].signInFailure = signInFailure != nil
        }
    }

    /// Starts access to the files the connection reads. One its connection string names that can't be opened fails as a
    /// `ConnectionFileFailure`; the SSH tunnel's key and config files fail as its failures.
    private func openFiles(of profile: ConnectionProfile) async throws -> ConnectionFileGrant {
        do {
            return try await fileAccess.open(profile)
        } catch let failure as SSHTunnelFailure {
            throw failure
        } catch {
            throw ConnectionFileFailure(error: error)
        }
    }

    // MARK: SSH tunnels (CONN-16)

    /// Opens the connection's SSH tunnel, if it goes through one, and points it at the tunnel's local port. Whatever
    /// fails on the way is an `SSHTunnelFailure`.
    private func openTunnel(
        for profile: inout ConnectionProfile, grant: ConnectionFileGrant, initiator: ConnectInitiator
    ) async throws -> (any SSHTunnelSession)? {
        guard let settings = grant.current(profile.ssh) else { return nil }
        let id = profile.id
        let refusal = HostKeyRefusal()
        let tunnel: any SSHTunnelSession
        do {
            let request = SSHTunnelRequest(
                settings: settings, secret: try savedSSHSecrets(for: id).secret(for: settings),
                target: try SSHForwarding.target(of: profile.uri),
                trust: { [weak self] key in
                    // Only a connect the user started asks; any other fails at once (CONN-16).
                    guard !refusal.refuses(for: settings, initiator: initiator),
                        let surface = initiator.questionSurface, let self
                    else { return false }
                    return await self.trustHostKey(
                        key, connection: id, surface: surface, previous: settings.previousHostKey(for: key))
                })
            tunnel = try await tunnels.open(request, report: { _ in })
        } catch {
            switch refusal.value {
            case .mayNotAsk?: throw SSHTunnelFailure.hostKeyNotChecked(connection: profile.name)
            case .unreadableTrustedKey?: throw SSHTunnelFailure(SSHTunnelFailure.unreadableTrustedKey)
            case nil: throw SSHTunnelFailure(Problem.unexpected(error))
            }
        }
        profile.ssh = settings
        profile.ssh?.forwardedPort = tunnel.localPort
        return tunnel
    }

    /// Follows whether the connection's servers can be reached into its node.
    private func watchReachability(of client: any DatabaseClient, for id: UUID, token: UUID) -> Task<Void, Never> {
        Task { [weak self] in
            for await isReachable in client.serverReachability() {
                guard let self, self.sessions[id]?.token == token, let index = self.index(of: id) else { return }
                if self.connections[index].isUnreachable == isReachable {
                    self.connections[index].isUnreachable = !isReachable
                }
            }
        }
    }

    /// Follows a tunnel's status into its connection's state.
    private func watch(_ tunnel: (any SSHTunnelSession)?, for id: UUID, token: UUID) -> Task<Void, Never>? {
        guard let tunnel else { return nil }
        return Task { [weak self] in
            for await status in tunnel.statusUpdates() {
                await self?.tunnelStatusChanged(status, for: id, token: token)
            }
        }
    }

    /// Shows a restart as it happens; a tunnel that gave up closes the connection, since nothing gets through it.
    private func tunnelStatusChanged(_ status: SSHTunnelStatus, for id: UUID, token: UUID) async {
        guard sessions[id]?.token == token, let index = index(of: id) else { return }
        connections[index].tunnel = status
        guard case .failed(let problem) = status else { return }
        let session = sessions.removeValue(forKey: id)
        forgetDocuments(of: id)
        connections[index].databases = []
        connections[index].state = .failed(problem)
        connections[index].isUnreachable = false
        connections[index].sshFailure = .failed
        for observer in disconnectObservers { observer(id) }
        await close(session)
    }

    /// Asks whether to trust a connection's SSH host key; trusted, it's saved with the connection and checked on every
    /// connection from then on. Never for a connection being deleted, which saving would put back.
    private func trustHostKey(
        _ key: SSHHostKeyRecord, connection id: UUID, surface: HostKeyPrompt.Surface, previous: SSHHostKeyRecord?
    ) async -> Bool {
        guard !deleting.contains(id), let name = node(id)?.profile.name,
            await askToTrust(key, connection: name, surface: surface, previous: previous)
        else { return false }
        // Deleted, or no longer through SSH, while the user was answering: nothing left to trust it for.
        guard !deleting.contains(id), let index = index(of: id), connections[index].profile.ssh != nil else {
            return false
        }
        connections[index].profile.ssh?.trust(key)
        do {
            try repository?.save(connections[index].profile, password: .keep)
        } catch {
            Self.logger.error("Couldn't save a trusted SSH host key: \(String(describing: error), privacy: .private)")
        }
        return true
    }

    /// The host-key question `surface` shows now: the first one waiting there.
    public func hostKeyPrompt(on surface: HostKeyPrompt.Surface) -> HostKeyPrompt? {
        hostKeyPrompts.first { $0.surface == surface }
    }

    /// Withdraws, as declined, the questions only `surface` could show: it went away, so no one can answer them.
    public func withdrawHostKeyQuestions(on surface: HostKeyPrompt.Surface) {
        for prompt in hostKeyPrompts where prompt.surface == surface { answerHostKey(prompt.id, trust: false) }
    }

    /// Waits for the user's answer about `key`, asked on `surface`. False when the attempt that asked is cancelled
    /// meanwhile, or the surface goes away (the question goes with them).
    func askToTrust(
        _ key: SSHHostKeyRecord, connection name: String, surface: HostKeyPrompt.Surface, previous: SSHHostKeyRecord?
    ) async -> Bool {
        let prompt = HostKeyPrompt(connection: name, key: key, previous: previous, surface: surface)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                hostKeyAnswers[prompt.id] = continuation
                hostKeyPrompts.append(prompt)
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.answerHostKey(prompt.id, trust: false) }
        }
    }

    /// The user's answer to a host-key question.
    public func answerHostKey(_ id: UUID, trust: Bool) {
        hostKeyPrompts.removeAll { $0.id == id }
        hostKeyAnswers.removeValue(forKey: id)?.resume(returning: trust)
    }

    /// A file that moved, or whose bookmark went stale, is saved with its new path and bookmark, so the next launch
    /// finds it directly. Best effort: the old bookmark still resolves.
    private func rememberFiles(_ grant: ConnectionFileGrant, for id: UUID) {
        guard grant.hasChanges, !deleting.contains(id), let index = index(of: id) else { return }
        let updated = grant.applied(to: connections[index].profile)
        connections[index].profile = updated
        do {
            try repository?.save(updated, password: .keep)
        } catch {
            Self.logger.error("Couldn't save moved connection files: \(String(describing: error), privacy: .private)")
        }
    }

    public func disconnect(_ id: UUID) async {
        guard let index = index(of: id) else { return }
        // An attempt still under way would otherwise install its client later, for the settings it started with.
        attempts.removeValue(forKey: id)?.task.cancel()
        let session = sessions.removeValue(forKey: id)
        forgetDocuments(of: id)
        connections[index].state = .disconnected
        connections[index].connectingSince = nil
        connections[index].isUnreachable = false
        connections[index].tunnel = nil
        connections[index].sshFailure = nil
        connections[index].fileFailure = false
        connections[index].signInFailure = false
        connections[index].databases = []
        expandedConnections.remove(id)
        expandedDatabases = expandedDatabases.filter { $0.connection != id }
        if let selection, selection.connectionID == id, selection != .connection(id) {
            self.selection = .connection(id)
        }
        for observer in disconnectObservers { observer(id) }
        await close(session)
    }

    /// Closes a session's client, then its SSH tunnel, then gives up access to its files.
    private func close(_ session: Session?) async {
        guard let session else { return }
        session.monitor?.cancel()
        session.reachability?.cancel()
        await session.client.close()
        // Only with the pool gone may the tunnel free its local port (ARCHITECTURE §4.4): a reconnect could otherwise
        // reach whatever else binds it.
        await session.tunnel?.stop()
        session.files.release()
    }

    /// Reloads databases. Open databases stay open and reload their collections, showing the old list meanwhile (QA
    /// F-M4-3: Refresh collapsed every database, and rebuilding the tree under open rows left stale rows, F-M6-5);
    /// closed ones forget theirs.
    public func refresh(_ id: UUID) async {
        guard let session = sessions[id], index(of: id) != nil else { return await connect(id) }
        do {
            let databases = try await session.client.listDatabases()
            // Disconnected or reconnected meanwhile: the list belongs to a client that's gone.
            guard sessions[id]?.token == session.token, let index = self.index(of: id) else { return }
            let names = Set(databases.map(\.name))
            expandedDatabases = expandedDatabases.filter { $0.connection != id || names.contains($0.database) }
            let open = Set(expandedDatabases.filter { $0.connection == id }.map(\.database))
            let previous = connections[index].databases
            connections[index].databases = databases.map { info in
                var node = DatabaseNode(info: info)
                if open.contains(info.name), let old = previous.first(where: { $0.info.name == info.name }),
                    case .loaded = old.collections
                {
                    node.collections = old.collections
                }
                return node
            }
            // Statistics describe the old catalog; the collections' own tabs (and their unrun queries) stay.
            forgetOverviews(of: id)
            for database in open.sorted() { await loadCollections(database: database, connection: id, reload: true) }
        } catch {
            // Only the session that failed closes. If it's gone already, whatever replaced it is left alone, and a
            // deleted connection shifted the rows, so the row is looked up again.
            guard sessions[id]?.token == session.token else { return }
            sessions[id] = nil
            forgetDocuments(of: id)
            forgetOverviews(of: id)
            if let index = self.index(of: id) {
                connections[index].state = .failed(Problem.unexpected(error))
                connections[index].isUnreachable = false
                connections[index].tunnel = nil
                connections[index].sshFailure = nil
                connections[index].fileFailure = false
                connections[index].signInFailure = false
                connections[index].databases = []
            }
            // Its client is going: whatever runs on it stops and says why, as on Disconnect (QA review Rm5).
            for observer in disconnectObservers { observer(id) }
            await close(session)
        }
    }

    // MARK: Expansion (drives lazy loading)

    public func setExpanded(_ expanded: Bool, connection id: UUID) async {
        expand(expanded, connection: id, connecting: false)
        if expanded { await connect(id) }
    }

    public func setExpanded(_ expanded: Bool, database: String, connection id: UUID) async {
        expand(expanded, database: database, connection: id, loading: false)
        if expanded { await loadCollections(database: database, connection: id) }
    }

    /// The sidebar's disclosure for a connection. The state changes at once, because the row reads it back in the same
    /// update (a change made a turn later flipped rows open and shut and left them without children, QA F-M6-5);
    /// connecting carries on in the background.
    public func expand(_ expanded: Bool, connection id: UUID) {
        expand(expanded, connection: id, connecting: true)
    }

    /// The sidebar's disclosure for a database: changes at once, and loads its collections in the background.
    public func expand(_ expanded: Bool, database: String, connection id: UUID) {
        expand(expanded, database: database, connection: id, loading: true)
    }

    private func expand(_ expanded: Bool, connection id: UUID, connecting: Bool) {
        if expanded {
            expandedConnections.insert(id)
            if connecting { Task { await connect(id) } }
        } else {
            expandedConnections.remove(id)
        }
    }

    private func expand(_ expanded: Bool, database: String, connection id: UUID, loading: Bool) {
        let key = DatabaseKey(id, database)
        if expanded {
            expandedDatabases.insert(key)
            if loading { Task { await loadCollections(database: database, connection: id) } }
        } else {
            expandedDatabases.remove(key)
        }
    }

    /// Lists collections of a database once; later calls reuse the result unless it failed. `reload` lists them again
    /// even when loaded, keeping the old list on screen until the new one arrives. A call made while a listing is under
    /// way waits for that one.
    ///
    /// The listing runs in a task of its own, because the sidebar and the models that ask share it: one caller giving
    /// up mustn't fail it for the others. The sidebar's "Loading…" row starts a listing whose first state change
    /// replaces the row, which cancels the row's task; against a remote server the listing was still queued then, and
    /// every open database read "Something went wrong".
    public func loadCollections(database: String, connection id: UUID, reload: Bool = false) async {
        guard let session = sessions[id], let path = databasePath(id, database) else { return }
        let key = DatabaseKey(id, database)
        if let load = collectionLoads[key], load.session == session.token { return await load.task.value }
        switch connections[path.connection].databases[path.database].collections {
        case .loaded: if !reload { return }
        // Loading always has a listing registered, joined above.
        case .idle, .loading, .failed:
            connections[path.connection].databases[path.database].collections = .loading(progress: nil)
        }
        let token = UUID()
        // Starts only once this call awaits it, so it's always registered before it ends.
        let task = Task {
            let result: Loadable<[CollectionInfo]>
            do {
                result = .loaded(try await session.client.listCollections(in: database))
            } catch {
                result = .failed(Problem.unexpected(error))
            }
            if collectionLoads[key]?.token == token { collectionLoads[key] = nil }
            // Reconnected meanwhile: the list belongs to a client that's gone.
            if sessions[id]?.token == session.token, let path = databasePath(id, database) {
                connections[path.connection].databases[path.database].collections = result
                refreshViewFlags(connection: id, database: database)
            }
        }
        collectionLoads[key] = CollectionLoad(token: token, session: session.token, task: task)
        await task.value
    }

    /// Documents models made before their database's collections were listed learn whether they show a view (QA
    /// review Rm3: one opened from Recents or a link stayed editable).
    private func refreshViewFlags(connection id: UUID, database: String) {
        for tab in tabs where tab.connectionID == id && tab.namespace.database == database {
            guard let model = documentModels[tab.id], let info = collectionInfo(tab.namespace, connection: id) else {
                continue
            }
            model.isView = info.kind == .view
        }
    }

    // MARK: Documents

    /// The Documents model for a tab, or nil while its connection isn't connected.
    public func documents(for tab: WorkspaceTab) -> DocumentsModel? {
        guard let client = sessions[tab.connectionID]?.client else { return nil }
        if let cached = documentModels[tab.id] { return cached }
        let defaults = modelDefaults()
        let profile = node(tab.connectionID)?.profile
        let model = DocumentsModel(
            namespace: tab.namespace, client: client, pageSize: defaults.pageSize, maxTimeMS: defaults.maxTimeMS,
            draft: QueryDraft(textByField: tab.queryText),
            connection: profile.map(ConnectionSafetyFlags.init) ?? ConnectionSafetyFlags(),
            isView: collectionInfo(tab.namespace, connection: tab.connectionID)?.kind == .view)
        model.viewMode = defaults.viewMode
        let tabID = tab.id
        model.onRun = { [weak self] draft, _ in self?.rememberQuery(draft, tab: tabID) }
        let connectionID = tab.connectionID
        let namespace = tab.namespace
        model.onRunFinished = { [weak self] draft, page in
            self?.recordHistory(draft, page: page, connection: connectionID, namespace: namespace, tab: tabID)
        }
        documentModels[tab.id] = model
        return model
    }

    /// Closes every editor sheet, its work discarded: the person chose to quit. Closing them through their models (not
    /// only their windows) keeps SwiftUI from presenting them again, which kept the app from terminating.
    public func discardEditorsForQuit() {
        cancelEditor()
        for model in documentModels.values { model.editor = nil }
    }

    /// An editor sheet holds work quitting would throw away (QA F-M7-5): a document or connection with unsaved changes.
    public var hasUnsavedEditorWork: Bool {
        if editor?.hasChanges == true { return true }
        return documentModels.values.contains { $0.editor?.hasUnsavedChanges == true }
    }

    /// Brings open collections up to Settings ▸ General as it changes (QA F-M5-8: only views opened afterwards
    /// followed it). The time limit applies to their next request, the page size to their next Run.
    ///
    /// Only what changed is passed on: every preferences write (a window's frame, a column's width) posts the same
    /// notification, and re-sending the page size would undo a page size the user chose in a collection (QA review R3).
    public func applyQueryDefaults() {
        let defaults = queryDefaults()
        guard let previous = appliedQueryDefaults else { return }  // nothing open yet follows anything
        appliedQueryDefaults = defaults
        if defaults.maxTimeMS != previous.maxTimeMS {
            for model in documentModels.values { model.maxTimeMS = defaults.maxTimeMS }
            for model in aggregationModels.values { model.maxTimeMS = defaults.maxTimeMS }
            for model in indexesModels.values { model.maxTimeMS = defaults.maxTimeMS }
        }
        if defaults.pageSize != previous.pageSize {
            for model in documentModels.values { model.applyDefaultPageSize(defaults.pageSize) }
        }
    }

    /// The defaults open collections last followed: those the first of them was made with, then each change passed on.
    private var appliedQueryDefaults: QueryDefaults?

    /// The defaults a new Documents, Aggregation or Indexes model starts with.
    private func modelDefaults() -> QueryDefaults {
        let defaults = queryDefaults()
        if appliedQueryDefaults == nil { appliedQueryDefaults = defaults }
        return defaults
    }

    public var activeTab: WorkspaceTab? { tabs.first { $0.id == activeTabID } }

    /// A collection as the loaded catalog lists it; nil until its database's collections are listed.
    public func collectionInfo(_ namespace: MongoNamespace, connection id: UUID) -> CollectionInfo? {
        guard let path = databasePath(id, namespace.database) else { return nil }
        return connections[path.connection].databases[path.database].collections.value?.first {
            $0.name.utf8.elementsEqual(namespace.collection.utf8)
        }
    }

    /// The open client for a connection, if connected.
    public func client(for id: UUID) -> (any DatabaseClient)? { sessions[id]?.client }

    /// The overview of a database (UI-08), or nil while its connection isn't connected.
    public func overview(of database: String, connection id: UUID) -> DatabaseOverviewModel? {
        guard let client = sessions[id]?.client else { return nil }
        let key = DatabaseKey(id, database)
        if let cached = overviewModels[key] { return cached }
        let model = DatabaseOverviewModel(database: database, client: client)
        overviewModels[key] = model
        return model
    }

    /// The overview of a connection's databases (UI-09), or nil while it isn't connected.
    public func overview(of id: UUID) -> ConnectionOverviewModel? {
        guard let client = sessions[id]?.client else { return nil }
        if let cached = connectionOverviews[id] { return cached }
        let model = ConnectionOverviewModel(client: client)
        connectionOverviews[id] = model
        return model
    }

    /// Shows a database from the connection overview, expanding it in the sidebar.
    public func showDatabase(_ database: String, connection id: UUID) async {
        selection = .database(id, database)
        await setExpanded(true, database: database, connection: id)
    }

    /// Shows a collection from the database overview, revealing it in the sidebar.
    public func showCollection(
        _ name: String, database: String, connection id: UUID, section: CollectionSection? = nil
    ) async {
        selection =
            section.map { .section(id, database: database, collection: name, $0) }
            ?? .collection(id, database: database, name: name)
        await setExpanded(true, database: database, connection: id)
    }

    /// Forgets the database and connection overviews (their statistics), so they load again.
    private func forgetOverviews(of id: UUID) {
        overviewModels = overviewModels.filter { $0.key.connection != id }
        connectionOverviews[id] = nil
    }

    /// Forgets everything that holds the connection's client: the overviews, each collection's models, and the
    /// collection listings under way (they'd still be sent on a client that's closing, and closing would wait for them).
    private func forgetDocuments(of id: UUID) {
        for (key, load) in collectionLoads where key.connection == id { load.task.cancel() }
        collectionLoads = collectionLoads.filter { $0.key.connection != id }
        forgetOverviews(of: id)
        let tabIDs = Set(tabs.filter { $0.connectionID == id }.map(\.id))
        // An export can't go on without its connection: stop it, and say so (QA F-M10-3: the sheet just closed).
        let exports =
            documentModels.filter { tabIDs.contains($0.key) }.compactMap(\.value.presentedExport)
            + aggregationModels.filter { tabIDs.contains($0.key) }.compactMap(\.value.presentedExport)
        let stopped = exports.filter(\.state.isRunning)
        for export in stopped { export.cancel() }
        if let export = stopped.first, let node = node(id) {
            let collection = export.namespace.collection
            let connection = node.profile.name
            problem = Problem(
                title: String(
                    localized: "workspace.exportStopped", defaultValue: "The export of “\(collection)” stopped"),
                message: String(
                    localized: "workspace.exportStoppedMessage",
                    defaultValue: "“\(connection)” was disconnected while it ran, so nothing was saved."),
                recoverySuggestion: String(
                    localized: "workspace.exportStoppedSuggestion", defaultValue: "Connect again and export once more.")
            )
        }
        documentModels = documentModels.filter { !tabIDs.contains($0.key) }
        aggregationModels = aggregationModels.filter { !tabIDs.contains($0.key) }
        indexesModels = indexesModels.filter { !tabIDs.contains($0.key) }
    }

    // MARK: Tabs (UI-03)

    /// How many collections keep their working state; the least recently used beyond this are forgotten, except those
    /// holding the user's unsaved work, which stay (above the cap if need be) until the user is done with them.
    public static let maxTabs = 20
    /// How many of the most recent collections the sidebar lists under Recents.
    public static let maxRecents = 8

    /// Query bar text and pipelines that agents put in tabs without running them, by tab: they're the agent's, so
    /// replacing them loses nothing of the user's, until the user edits them.
    private var agentText: [UUID: AgentText] = [:]

    private struct AgentText {
        var query: QueryDraft?
        var pipeline: String?
    }

    /// The sidebar's Recents: the last few collections visited, most recent first.
    public var recentTabs: ArraySlice<WorkspaceTab> { tabs.prefix(Self.maxRecents) }

    /// Shows the collection `kind`, restoring its state if it was visited before.
    public func openTab(_ kind: WorkspaceTab.Kind) {
        if let existing = tabs.first(where: { $0.kind == kind }) {
            activate(existing.id)
            return
        }
        let tab = WorkspaceTab(kind: kind)
        tabs.insert(tab, at: 0)
        forgetStaleTabs()
        activate(tab.id)
    }

    /// Shows a visited collection and moves it to the top of Recents.
    public func activate(_ id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        let tab = tabs.remove(at: index)
        tabs.insert(tab, at: 0)
        activeTabID = id
        if selection?.collectionKind != tab.kind { selection = tab.selection }
        saveTabs()
    }

    /// Forgets a collection's state (agents' close_tab, deleted connections, the Recents cap). Closing the one on
    /// screen shows the next most recent.
    public func closeTab(_ id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        tabs.remove(at: index)
        documentModels[id] = nil
        historyModels[id] = nil
        aggregationModels[id] = nil
        indexesModels[id] = nil
        agentText[id] = nil
        if activeTabID == id {
            if tabs.isEmpty {
                activeTabID = nil
                if let connection = selection?.connectionID, selection?.collectionKind != nil {
                    selection = .connection(connection)
                }
            } else {
                activate(tabs[min(index, tabs.count - 1)].id)
            }
        }
        saveTabs()
    }

    /// Index management for a tab's collection (cached per tab).
    public func indexes(for tab: WorkspaceTab) -> IndexesModel? {
        guard let client = sessions[tab.connectionID]?.client else { return nil }
        if let cached = indexesModels[tab.id] { return cached }
        let profile = node(tab.connectionID)?.profile
        let model = IndexesModel(
            namespace: tab.namespace, client: client,
            connection: profile.map(ConnectionSafetyFlags.init) ?? ConnectionSafetyFlags(),
            maxTimeMS: modelDefaults().maxTimeMS)
        indexesModels[tab.id] = model
        return model
    }

    /// The aggregation builder for a tab (cached per tab), restored from the tab's saved pipeline text.
    public func aggregation(for tab: WorkspaceTab) -> AggregationModel? {
        guard let client = sessions[tab.connectionID]?.client else { return nil }
        if let cached = aggregationModels[tab.id] { return cached }
        let profile = node(tab.connectionID)?.profile
        let model = AggregationModel(
            namespace: tab.namespace, client: client,
            connection: profile.map(ConnectionSafetyFlags.init) ?? ConnectionSafetyFlags(),
            maxTimeMS: modelDefaults().maxTimeMS)
        if !tab.pipelineText.isEmpty { _ = model.open(pipelineText: tab.pipelineText) }
        let tabID = tab.id
        let connection = tab.connectionID
        let namespace = tab.namespace
        model.onRun = { [weak self] text in self?.rememberPipeline(text, for: tabID) }
        model.onRunFinished = { [weak self] text, result in
            guard let self, history != nil else { return }
            let entry = QueryHistoryEntry.aggregate(
                connectionID: connection, namespace: namespace, pipeline: text, duration: result?.duration,
                resultCount: result?.documents.count)
            let history = tabs.first { $0.id == tabID }.flatMap { historyModel(for: $0) }
            Task { await history?.record(entry) }
        }
        aggregationModels[tab.id] = model
        return model
    }

    /// The history list for a tab's collection (cached per tab), or nil when history is off.
    public func historyModel(for tab: WorkspaceTab) -> QueryHistoryModel? {
        guard let history else { return nil }
        if let cached = historyModels[tab.id] { return cached }
        let model = QueryHistoryModel(connectionID: tab.connectionID, namespace: tab.namespace, store: history)
        historyModels[tab.id] = model
        return model
    }

    /// `page` is nil for a run that was cancelled or failed: recorded without a duration or count.
    private func recordHistory(
        _ draft: QueryDraft, page: DocumentPage?, connection: UUID, namespace: MongoNamespace, tab: UUID
    ) {
        guard history != nil else { return }
        let entry = QueryHistoryEntry.find(
            connectionID: connection, namespace: namespace, filter: draft.filter, projection: draft.projection,
            sort: draft.sort, collation: draft.collation, limit: draft.limit, skip: draft.skip,
            duration: page?.duration, resultCount: page?.documents.count)
        let model = tabs.first { $0.id == tab }.flatMap { historyModel(for: $0) }
        Task { await model?.record(entry) }
    }

    /// Switches what a collection tab shows (Documents, Aggregation, Indexes) and remembers it.
    public func setSection(_ section: CollectionSection, for id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }), tabs[index].section != section else { return }
        tabs[index].section = section
        // Links and agents switch sections too: keep the sidebar's highlight on the section shown.
        if id == activeTabID, selection?.collectionKind == tabs[index].kind { selection = tabs[index].selection }
        saveTabs()
    }

    /// Remembers a tab's aggregation pipeline text.
    public func rememberPipeline(_ text: String, for id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }), tabs[index].pipelineText != text else { return }
        tabs[index].pipelineText = text
        saveTabs()
    }

    /// Keeps the tab's query text (not its results) so it survives relaunch (UI-03).
    private func rememberQuery(_ draft: QueryDraft, tab id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        tabs[index].queryText = draft.textByField
        saveTabs()
    }

    private func saveTabs() {
        stateStore.save(WorkspaceState(tabs: tabs, activeTabID: activeTabID))
    }

    /// Restores saved tabs whose connection still exists. Nothing connects until a tab is shown.
    private func restoreTabs() {
        let state = stateStore.load()
        let known = Set(connections.map(\.id))
        // Older builds saved duplicate tabs (⌘T) in strip order: keep one per collection, within the cap.
        var seen = Set<WorkspaceTab.Kind>()
        tabs = Array(
            state.tabs.filter { known.contains($0.connectionID) && seen.insert($0.kind).inserted }.prefix(Self.maxTabs))
        if let active = state.activeTabID, let tab = tabs.first(where: { $0.id == active }) {
            activeTabID = active
            selection = tab.selection
        }
    }

    // MARK: Helpers

    private func index(of id: UUID) -> Int? { connections.firstIndex { $0.id == id } }

    private func databasePath(_ id: UUID, _ database: String) -> (connection: Int, database: Int)? {
        guard let c = index(of: id), let d = connections[c].databases.firstIndex(where: { $0.info.name == database })
        else {
            return nil
        }
        return (c, d)
    }
}

// MARK: - Menu bar commands

/// What the menu bar's Connection commands act on, and whether they're enabled. The Connection menu acts on
/// the connection that owns the sidebar selection.
extension WorkspaceModel {
    /// The connection that owns the sidebar selection, if it still exists.
    public var selectedConnection: ConnectionNode? { selection?.connectionID.flatMap { node($0) } }

    /// "Connect" is offered while the selected connection is neither open nor opening.
    public var canConnectSelection: Bool {
        guard let state = selectedConnection?.state else { return false }
        return state != .connected && state != .connecting
    }

    /// "Disconnect" and "Refresh" need an open connection.
    public var isSelectionConnected: Bool { selectedConnection?.state == .connected }

    /// While the selected connection is opening, Disconnect reads "Cancel Connecting" and stops the attempt (QA
    /// F-M2-1: nothing could stop a connect to a host that never answers, for the whole server selection timeout).
    public var isSelectionConnecting: Bool { selectedConnection?.state == .connecting }

    public func connectSelection() async {
        if let id = selectedConnection?.id { await setExpanded(true, connection: id) }
    }

    public func disconnectSelection() async {
        if let id = selectedConnection?.id { await disconnect(id) }
    }

    public func refreshSelection() async {
        if let id = selectedConnection?.id { await refresh(id) }
    }

    public func editSelection() {
        if let id = selectedConnection?.id { beginEditing(id) }
    }

    public func duplicateSelection() {
        if let id = selectedConnection?.id { beginDuplicate(id) }
    }

    public func deleteSelection() {
        if let id = selectedConnection?.id { requestDelete(id) }
    }
}

extension WorkspaceModel {
    /// Whether closing the tab would lose the user's work: query bar text or pipeline stages they haven't run, a
    /// document editor with changes, a write waiting for their confirmation, or an open Create Index form. Only models
    /// the tab already has are looked at (asking never creates one).
    public func hasUnsavedWork(inTab id: UUID) -> Bool {
        if hasUnrunQuery(inTab: id) || hasUnrunPipeline(inTab: id) { return true }
        if let documents = documentModels[id] {
            if documents.gate.pending != nil || documents.editor?.gate.pending != nil { return true }
            if documents.editor?.hasUnsavedChanges == true { return true }
        }
        if aggregationModels[id]?.gate.pending != nil { return true }
        if let indexes = indexesModels[id], indexes.draft != nil || indexes.gate.pending != nil { return true }
        return false
    }

    /// Query bar text the user changed since it last ran: the tab remembers only what ran (UI-03), so nothing else
    /// keeps it. Text an agent put there without running it is the agent's until the user edits it.
    public func hasUnrunQuery(inTab id: UUID) -> Bool {
        guard let documents = documentModels[id], let tab = tabs.first(where: { $0.id == id }) else { return false }
        let draft = documents.draft
        return draft != QueryDraft(textByField: tab.queryText) && draft != agentText[id]?.query
    }

    /// Pipeline stages the user changed since they last ran (or opened): as with query text, only what ran is
    /// remembered. An agent's pipeline is the agent's until the user edits it.
    public func hasUnrunPipeline(inTab id: UUID) -> Bool {
        guard let aggregation = aggregationModels[id], let tab = tabs.first(where: { $0.id == id }) else {
            return false
        }
        let pipeline = Self.stages(of: aggregation)
        return pipeline != Self.stages(of: tab.pipelineText) && pipeline != agentText[id]?.pipeline
    }

    /// Whether the tab's Documents section is loading a query or counting its matches (replacing its text now
    /// stops them), or a write from it waits for the user's confirmation.
    public func isQueryBusy(inTab id: UUID) -> Bool {
        guard let documents = documentModels[id] else { return false }
        return documents.page.isLoading || documents.matchCount.isLoading || documents.gate.pending != nil
    }

    /// Whether the tab's pipeline is running (one with `$merge` may be writing, and an agent's run would stop it), or
    /// waits for the user to confirm its write.
    public func isPipelineBusy(inTab id: UUID) -> Bool {
        guard let aggregation = aggregationModels[id] else { return false }
        return aggregation.results.isLoading || aggregation.gate.pending != nil
    }

    /// Marks the tab's query bar text as an agent's, which it put there without running it.
    public func rememberAgentQuery(inTab id: UUID) {
        agentText[id, default: AgentText()].query = documentModels[id]?.draft
    }

    /// Marks the tab's pipeline as an agent's, which it put there without running it.
    public func rememberAgentPipeline(inTab id: UUID) {
        agentText[id, default: AgentText()].pipeline = aggregationModels[id].map(Self.stages(of:))
    }

    /// Whether showing `kind` would keep more than `maxTabs` collections, because every one it could forget holds
    /// unsaved work or is running something. An agent's open is refused then; the user's own goes ahead, above the cap.
    public func wouldExceedTabCap(opening kind: WorkspaceTab.Kind) -> Bool {
        guard !tabs.contains(where: { $0.kind == kind }) else { return false }
        let forgettable = tabs.filter { !isKept($0.id) }.count
        return tabs.count + 1 - Self.maxTabs > forgettable
    }

    /// Forgets the least recently used collections beyond `maxTabs`, never one holding unsaved work or running
    /// something (its results would never be seen), nor the newest (the one being opened).
    private func forgetStaleTabs() {
        var excess = tabs.count - Self.maxTabs
        for stale in tabs.dropFirst().reversed() where excess > 0 && !isKept(stale.id) {
            closeTab(stale.id)
            excess -= 1
        }
    }

    /// A tab the Recents cap never forgets.
    private func isKept(_ id: UUID) -> Bool {
        hasUnsavedWork(inTab: id) || isQueryBusy(inTab: id) || isPipelineBusy(inTab: id)
    }

    /// A builder's pipeline as its stages render, so formatting between them isn't taken for a change.
    private static func stages(of model: AggregationModel) -> String {
        model.isRawMode ? stages(of: model.rawText) : model.draft.rawText
    }

    private static func stages(of text: String) -> String {
        guard !text.isEmpty else { return PipelineDraft().rawText }
        return (try? PipelineDraft(rawText: text))?.rawText ?? text
    }
}
