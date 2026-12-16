import BisonDomain
import BisonDriver
import Foundation
import MCPAudit
import MCPPolicy
import Observation
import SuiteCore
import SuiteKeychain
import SuiteStorage
import SuiteUpdates

/// The composition root: the one object that owns app-wide models and injected services.
/// Created once in the app's `@main` type and passed down explicitly — no singletons elsewhere.
@Observable
public final class AppEnvironment {
    public let configuration: LaunchConfiguration
    public let workspace: WorkspaceModel
    /// AI agent access (MCP). Always present; off until enabled in Settings ▸ Agents.
    public let agents: AgentsHost
    /// The Query Builder and saved queries (QRY-05, QRY-09).
    public let queryBuilder: QueryBuilderModel
    /// Dashboards (DSH-01…).
    public let dashboards: DashboardsModel
    /// Checks for a newer version (UPD-01). Nil in builds from source, which have none (UPD-03).
    public let updates: UpdatesModel?

    public init(
        configuration: LaunchConfiguration, workspace: WorkspaceModel, agents: AgentsHost,
        queryBuilder: QueryBuilderModel, dashboards: DashboardsModel, updates: UpdatesModel? = nil
    ) {
        self.configuration = configuration
        self.workspace = workspace
        self.agents = agents
        self.queryBuilder = queryBuilder
        self.dashboards = dashboards
        self.updates = updates
    }

    /// Environment for the running app. `presenter` shows agent approval requests (MCP-21); `open` opens a web page in
    /// the browser.
    public static func live(
        configuration: LaunchConfiguration = .resolve(), presenter: any ConfirmationPresenter = DenyAllPresenter(),
        open: @escaping (URL) -> Void = { _ in }, activate: @escaping @MainActor () async -> Bool = { false }
    ) -> AppEnvironment {
        let composition = compose(for: configuration)
        let defaults = configuration.defaults
        composition.workspace.queryDefaults = { QueryDefaults(defaults: defaults) }
        // Open collections follow Settings ▸ General as it changes (QA F-M5-8). For the app's life, like the workspace.
        let workspace = composition.workspace
        NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: defaults, queue: .main
        ) { _ in
            MainActor.assumeIsolated { workspace.applyQueryDefaults() }
        }
        if let hook = configuration.agentAccess {
            // Test/QA only: the keychain and defaults here are the isolated ones.
            try? composition.keychain.set(
                hook.token, service: AgentsHost.keychainService, account: AgentsHost.keychainAccount)
            var preferences = AgentPreferences.load(from: configuration.defaults)
            preferences.isEnabled = true
            preferences.port = hook.port
            preferences.confirmation = hook.confirmation
            preferences.save(to: configuration.defaults)
        }
        // Local only, a plain JSON file next to the database; the demo catalog writes nothing.
        let savedQueries: any SavedQueryStore =
            configuration.usesSampleCatalog
            ? InMemorySavedQueries()
            : FileSavedQueries(url: configuration.dataDirectory.appendingPathComponent("SavedQueries.json"))
        let queryBuilder = QueryBuilderModel(workspace: composition.workspace, store: savedQueries)
        composition.workspace.connectionDeleted = { id in
            try? await savedQueries.deleteQueries(ofConnection: id)
            await queryBuilder.reloadSavedQueries()
        }
        // Dashboards are files in a folder the user can point at a git checkout; the demo catalog keeps one in memory.
        let library =
            configuration.usesSampleCatalog
            ? DashboardLibrary(store: InMemoryDashboards(DashboardLibrary.demoDashboards))
            : DashboardLibrary(
                settingsURL: configuration.dataDirectory.appendingPathComponent("Dashboards.json"),
                defaultFolder: configuration.dataDirectory.appendingPathComponent("Dashboards", isDirectory: true))
        let dashboards = DashboardsModel(workspace: composition.workspace, library: library)
        let agents = AgentsHost(
            workspace: composition.workspace, auditStore: composition.database.map { AuditStore(database: $0) },
            keychain: composition.keychain, defaults: configuration.defaults, presenter: presenter, activate: activate,
            savedQueries: savedQueries, queryBuilder: queryBuilder, dashboards: dashboards)
        let updates = makeUpdates(for: configuration, open: open)
        // With the app, not with a window: daily checks also run while the main window is closed.
        updates?.start()
        return AppEnvironment(
            configuration: configuration, workspace: composition.workspace, agents: agents, queryBuilder: queryBuilder,
            dashboards: dashboards, updates: updates)
    }

    /// The address in the Info.plist decides: without one (or a test run's hook) nothing about updates exists.
    static func makeUpdates(for configuration: LaunchConfiguration, open: @escaping (URL) -> Void) -> UpdatesModel? {
        let system = ProcessInfo.processInfo.operatingSystemVersion
        guard let currentVersion = configuration.appVersion,
            let systemVersion = AppVersion("\(system.majorVersion).\(system.minorVersion).\(system.patchVersion)")
        else { return nil }
        if let hook = configuration.latestVersionHook {
            return UpdatesModel(
                client: HookLatestReleaseClient(hook: hook, currentVersion: currentVersion),
                currentVersion: currentVersion, systemVersion: systemVersion, defaults: configuration.defaults,
                // A test run never opens a browser.
                open: { _ in })
        }
        guard let url = configuration.latestVersionURL,
            let client = try? HTTPLatestReleaseClient(url: url, userAgent: "Tallhorn")
        else { return nil }
        return UpdatesModel(
            client: client, currentVersion: currentVersion, systemVersion: systemVersion,
            defaults: configuration.defaults, open: open)
    }

    struct Composition {
        var workspace: WorkspaceModel
        var database: AppDatabase?
        var keychain: any KeychainClient
    }

    static func makeWorkspace(for configuration: LaunchConfiguration) -> WorkspaceModel {
        compose(for: configuration).workspace
    }

    static let sampleUnreachableHost = "unreachable.invalid:27017"

    /// The shipping app keeps secrets in the data-protection keychain (its accessibility class is enforced) and moves
    /// items saved by earlier builds out of the login keychain as they're read. Ad-hoc signed Debug builds can't use
    /// the data-protection keychain, so they stay on the login keychain.
    static func liveKeychain(debug: Bool) -> any KeychainClient {
        guard !debug else { return LiveKeychainClient() }
        return MigratingKeychainClient(
            primary: LiveKeychainClient(usesDataProtectionKeychain: true), legacy: LiveKeychainClient())
    }

    /// One connection per agent level (and a production one capped at Read) on the test server, with stable ids,
    /// so QA and pen tests can exercise every level in one run.
    static func agentSeeds(uri: String) -> [ConnectionProfile] {
        func id(_ n: Int) -> UUID { UUID(uuidString: "0B150000-7E57-4C1A-B5E0-00000000010\(n)") ?? UUID() }
        return [
            ConnectionProfile(id: id(1), name: "Agents: Blocked", uri: uri, agentLevel: .blocked),
            ConnectionProfile(id: id(2), name: "Agents: Show in App", uri: uri, agentLevel: .showInApp),
            ConnectionProfile(id: id(3), name: "Agents: Read", uri: uri, agentLevel: .read),
            ConnectionProfile(id: id(4), name: "Agents: Read-Write", uri: uri, agentLevel: .readWrite),
            ConnectionProfile(
                id: id(5), name: "Agents: Production", uri: uri, environment: .production, agentLevel: .readWrite),
            ConnectionProfile(
                id: id(6), name: "Agents: Read-Only Connection", uri: uri, isReadOnly: true, agentLevel: .readWrite),
            ConnectionProfile(
                id: id(7), name: "Agents: Only qa_shop", uri: uri, agentLevel: .readWrite, agentDatabases: ["qa_shop"]),
        ]
    }
    /// Stable, so tabs restored across launches still find the seeded test connection.
    static let testClusterID = UUID(uuidString: "0B150000-7E57-4C1A-B5E0-000000000001") ?? UUID()

    /// Picks the connector, the connection store and the initial connections for a launch configuration.
    ///
    /// - Demo mode (sample catalog): in-memory everything, nothing written.
    /// - Otherwise: connections saved in `<dataDirectory>/Bison.sqlite`; passwords in the real Keychain,
    ///   or an in-memory keychain in test/QA modes. If the store can't open, fall back to memory and say so.
    static func compose(for configuration: LaunchConfiguration) -> Composition {
        if configuration.usesSampleCatalog {
            var seeds = [
                ConnectionProfile(name: "Sample", uri: "mongodb://sample.local:27017"),
                ConnectionProfile(name: "Unreachable", uri: "mongodb://\(sampleUnreachableHost)"),
            ]
            if let uri = configuration.testMongoDBURI {
                seeds.insert(
                    ConnectionProfile(id: testClusterID, name: "Test Cluster", uri: uri, environment: .development),
                    at: 0)
            }
            let database = try? AppDatabase.inMemory(
                migrations: StoredQueryHistory.migrations + AuditStore.migrations)
            let workspace = WorkspaceModel(
                connections: seeds,
                connector: InMemoryDatabaseConnector(
                    catalog: InMemoryDatabaseConnector.demoCatalog, documents: SampleData.demoDocuments,
                    failingHosts: [sampleUnreachableHost]),
                history: database.map { StoredQueryHistory(database: $0) })
            return Composition(workspace: workspace, database: database, keychain: InMemoryKeychainClient())
        }

        let keychain: any KeychainClient =
            configuration.usesInMemoryKeychain
            ? InMemoryKeychainClient() : liveKeychain(debug: LaunchConfiguration.isDebugBuild)
        let connector = LiveDatabaseConnector(
            trustBundleURL: configuration.dataDirectory.appendingPathComponent("TLS/ca-bundle.pem"))
        do {
            // One database file; each store brings its migrations (new lists are always appended at the end).
            let database = try AppDatabase(
                url: configuration.dataDirectory.appendingPathComponent("Bison.sqlite"),
                migrations: StoredConnectionRepository.migrations + StoredQueryHistory.migrations
                    + AuditStore.migrations)
            let repository = StoredConnectionRepository(database: database, keychain: keychain)
            var connections = try repository.loadAll()
            if let uri = configuration.testMongoDBURI {
                // Test/QA seed: shown but never saved.
                connections.insert(
                    ConnectionProfile(id: testClusterID, name: "Test Cluster", uri: uri, environment: .development),
                    at: 0)
                if configuration.agentAccess != nil { connections.insert(contentsOf: agentSeeds(uri: uri), at: 1) }
            }
            let workspace = WorkspaceModel(
                connections: connections, connector: connector, repository: repository,
                stateStore: FileWorkspaceStateStore(
                    url: configuration.dataDirectory.appendingPathComponent("Workspace.json")),
                history: StoredQueryHistory(database: database), tunnels: LiveSSHTunnels())
            return Composition(workspace: workspace, database: database, keychain: keychain)
        } catch {
            let workspace = WorkspaceModel(
                connector: connector,
                problem: Problem(
                    title: String(
                        localized: "appEnvironment.savedConnectionsCouldntBe",
                        defaultValue: "Saved connections couldn't be opened"),
                    message: String(
                        localized: "appEnvironment.connectionsYouAddNow",
                        defaultValue: "Connections you add now won't be saved."),
                    details: String(describing: error)),
                tunnels: LiveSSHTunnels())
            return Composition(workspace: workspace, database: nil, keychain: keychain)
        }
    }
}

/// Until the approval panel is installed, every confirmation is refused (fail closed, MCP-22).
public struct DenyAllPresenter: ConfirmationPresenter {
    public init() {}
    public func present(_ request: ConfirmationRequest, principal: Principal) async -> ConfirmationAnswer { .deny }
}
