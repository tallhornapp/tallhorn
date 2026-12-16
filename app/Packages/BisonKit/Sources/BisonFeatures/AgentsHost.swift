import BisonDomain
import BisonMCP
import Foundation
import MCPAudit
import MCPCore
import MCPPolicy
import MCPTransports
import Observation
import SuiteCore
import SuiteKeychain
import os

/// Settings ▸ Agents (SPEC §6.2, MCP-01, MCP-13, MCP-20). Stored as UI preferences; the token lives in the Keychain.
nonisolated public struct AgentPreferences: Codable, Hashable, Sendable {
    public var isEnabled = false
    /// 0 = automatic: a free port, kept across launches in `automaticPort`.
    public var port: UInt16 = 0
    /// The port automatic mode got (0 before the first start). Asked for again at every start, so clients set up with
    /// Bison's address keep working across launches and updates; a new one only when another app has taken it.
    public var automaticPort: UInt16 = 0
    /// Set when automatic mode found its port taken and moved, with a new token: kept until the user dismisses it.
    public var portMove: PortMove?

    /// Another app held the port clients were given, so agents moved to `to` (MCP-13).
    public struct PortMove: Codable, Hashable, Sendable {
        public let from: UInt16
        public let to: UInt16

        public init(from: UInt16, to: UInt16) {
            self.from = from
            self.to = to
        }
    }
    public var confirmation: AgentConfirmationSetting = .always
    public var redactionPatterns: [String] = Redactor.commonSecretPatterns
    public var shareSelectedDocuments = false
    public var bringToFront = true
    public var maxDocumentsPerCall = 50

    public init() {}

    enum CodingKeys: String, CodingKey {
        case isEnabled, port, automaticPort, portMove, confirmation, redactionPatterns, shareSelectedDocuments
        case bringToFront, maxDocumentsPerCall
    }

    /// Settings saved by another build may lack a key (a setting added since) or hold a value this build doesn't
    /// know. Each such key keeps its default, never the whole set: adding a setting must not reset the user's
    /// redaction patterns (or switch agents off).
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func value<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T {
            ((try? container.decodeIfPresent(T.self, forKey: key)) ?? nil) ?? fallback
        }
        let defaults = AgentPreferences()
        isEnabled = value(.isEnabled, defaults.isEnabled)
        port = value(.port, defaults.port)
        // Never a privileged or nonsense port, whatever was stored.
        let automatic = value(.automaticPort, defaults.automaticPort)
        automaticPort = automatic >= 1024 ? automatic : 0
        portMove = value(.portMove, defaults.portMove)
        confirmation = value(.confirmation, defaults.confirmation)
        redactionPatterns = value(.redactionPatterns, defaults.redactionPatterns)
        shareSelectedDocuments = value(.shareSelectedDocuments, defaults.shareSelectedDocuments)
        bringToFront = value(.bringToFront, defaults.bringToFront)
        maxDocumentsPerCall = value(.maxDocumentsPerCall, defaults.maxDocumentsPerCall)
    }

    static let defaultsKey = "agents.preferences"

    /// Redaction patterns as edited in Settings: one per line, trimmed, blanks and duplicates dropped.
    public static func parsePatterns(_ text: String) -> [String] {
        var seen = Set<String>()
        return text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// The patterns as editable text.
    public var patternsText: String { redactionPatterns.joined(separator: "\n") }

    /// Default secret patterns the user removed: agents now see those fields (the Settings pane warns). Compared
    /// ignoring case, as redaction matches: `*PASSWORD*` still covers `*password*`.
    public var removedDefaultPatterns: [String] {
        let current = Set(redactionPatterns.map { $0.lowercased() })
        return Redactor.commonSecretPatterns.filter { !current.contains($0.lowercased()) }
    }

    /// Puts back the removed default patterns, keeping the user's own.
    public mutating func restoreDefaultPatterns() {
        redactionPatterns += removedDefaultPatterns
    }

    /// The default patterns in effect now that `patterns` would drop (compared ignoring case, as redaction matches).
    /// Agents would start seeing those values at once, so Settings asks before applying such an edit (QA F-M13-1).
    public func defaultPatternsDropped(by patterns: [String]) -> [String] {
        let kept = Set(patterns.map { $0.lowercased() })
        let current = Set(redactionPatterns.map { $0.lowercased() })
        return Redactor.commonSecretPatterns.filter {
            current.contains($0.lowercased()) && !kept.contains($0.lowercased())
        }
    }

    public static func load(from defaults: UserDefaults) -> AgentPreferences {
        load(from: defaults, ignoringDomains: [UserDefaults.globalDomain])
    }

    static func load(
        from defaults: UserDefaults, ignoringDomains others: [String],
        hostGlobal: () -> Data? = AgentPreferences.currentHostGlobalData
    ) -> AgentPreferences {
        guard let data = storedData(in: defaults, ignoringDomains: others, hostGlobal: hostGlobal),
            let decoded = try? JSONDecoder().decode(AgentPreferences.self, from: data)
        else { return AgentPreferences() }
        return decoded
    }

    /// Agent settings count only as the user's own Settings saved them. `UserDefaults` also reads launch arguments
    /// (`open -a Bison --args -agents.preferences <hex>`) and the global domain (`defaults write -g …`), which any
    /// process can set without asking: through them an agent with a shell could start a Bison with agents on,
    /// approval off and nothing redacted. Launch arguments are dropped (the argument domain is per process, so nothing
    /// else changes), and a value that's in one of `others` is ignored, even when Bison's own domain holds the same:
    /// then Bison starts with its default settings, agents off.
    ///
    /// The global domain has a per-host part too (`defaults -currentHost write -g …`), which `UserDefaults` reads but
    /// `persistentDomain(forName:)` doesn't show: `hostGlobal` reads it.
    static func storedData(
        in defaults: UserDefaults, ignoringDomains others: [String],
        hostGlobal: () -> Data? = AgentPreferences.currentHostGlobalData
    ) -> Data? {
        var arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        if arguments.removeValue(forKey: defaultsKey) != nil {
            defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        }
        guard let data = defaults.data(forKey: defaultsKey) else { return nil }
        let planted =
            others.contains { defaults.persistentDomain(forName: $0)?[defaultsKey] as? Data == data }
            || hostGlobal() == data
        return planted ? nil : data
    }

    /// The value in the current host's global domain, any process can write there.
    static func currentHostGlobalData() -> Data? {
        CFPreferencesCopyValue(
            defaultsKey as CFString, kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
            as? Data
    }

    public func save(to defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.defaultsKey) }
    }

    var agentSettings: AgentSettings {
        AgentSettings(
            agentsEnabled: isEnabled, confirmation: confirmation, redactionPatterns: redactionPatterns,
            caps: ResultCaps(defaultDocuments: maxDocumentsPerCall), shareSelectedDocuments: shareSelectedDocuments,
            bringToFront: bringToFront)
    }
}

/// The agent indicator's state (MCP-42): gray when off, green when agents can only read, orange when they can write.
public enum AgentIndicator: Sendable, Equatable {
    case off, readOnly, readWrite
}

/// Runs Bison's MCP server for AI agents (M6): the localhost HTTP transport (ADR 0016), the tools, policy and
/// audit. Off by default; everything an agent does goes through `BisonPolicyEngine` and is audited once.
@Observable
public final class AgentsHost {
    public enum Status: Equatable {
        case off
        case running(port: UInt16)
        case failed(Problem)
    }

    public var preferences: AgentPreferences {
        didSet {
            guard preferences != oldValue else { return }
            preferences.save(to: defaults)
            scheduleReconcile()
        }
    }
    public private(set) var status: Status = .off

    /// Agents moved off the port clients were given, with a new token: clients need setting up again. Until dismissed.
    public var portMove: AgentPreferences.PortMove? { preferences.portMove }

    public func dismissPortMove() { preferences.portMove = nil }

    /// Whether the listener's port came from automatic mode (rather than the user's own choice).
    private var runsAutomatic = false
    /// The last calls, newest first (MCP-42 toolbar feed).
    public private(set) var recentCalls: [AuditRecord] = []
    /// The bearer token; empty until the server first starts (it's read from the Keychain lazily, so launching
    /// with agents off never touches the Keychain).
    public private(set) var token: String = ""
    /// A token operation that failed (Regenerate couldn't save); cleared by the next success.
    public private(set) var tokenProblem: Problem?
    /// Agent requests that couldn't be written to the activity log since launch. The log is then incomplete, and
    /// Settings says so (MCP-40: every request is recorded).
    public private(set) var droppedAuditRecords = 0
    public let auditStore: AuditStore?
    /// The Agent Activity window's model (one per app, so filters survive the window closing).
    public let auditLog: AuditLogModel?

    private let workspace: WorkspaceModel
    /// Saved queries and the Query Builder, for the query tools (nil where the app has none).
    private let savedQueries: (any SavedQueryStore)?
    private let queryBuilder: QueryBuilderModel?
    private let dashboards: DashboardsModel?
    private let keychain: any KeychainClient
    private let defaults: UserDefaults
    private let presenter: any ConfirmationPresenter
    private let activate: @MainActor () async -> Bool
    /// The policy's clock (limits, grants, lockouts), kept as what the host does with it: its type is generic.
    private let sleep: @Sendable (Duration) async throws -> Void
    private let runtimeFactory:
        @MainActor (
            AgentsHost, AuditStore, @escaping @Sendable (AuditRecord) -> Void,
            @escaping @Sendable ([PendingConfirmation]) -> Void
        ) throws -> Runtime
    private let now: () -> Date
    /// A client Bison paused after repeated denied requests (MCP-24). The main window shows a banner while the pause
    /// lasts, until the user lets it continue or dismisses it.
    public struct PausedClient: Hashable, Sendable {
        public let clientName: String
        public let until: Date
        let key: String
    }

    public private(set) var pausedClient: PausedClient?
    /// Requests waiting for the user, the one in the approval panel and those queued behind it, oldest first (MCP-42).
    public private(set) var pendingApprovals: [PendingApproval] = [] {
        didSet { onPendingApprovalsChange?(pendingApprovals) }
    }
    /// Called with every change to `pendingApprovals` (the approval card shows how many more are waiting).
    @ObservationIgnored public var onPendingApprovalsChange: (([PendingApproval]) -> Void)?
    /// Whether Settings is asking the user to confirm turning agents on (the consent sheet is showing).
    public private(set) var isAskingToEnable = false
    /// Asks for permission to post notifications, so approval reminders reach the user while Bison is in the
    /// background (MCP-23). Set where notifications are composed; nil in tests and UI tests.
    @ObservationIgnored public var requestNotificationPermission: (@MainActor () async -> Void)?
    private var runtime: Runtime?
    private var pendingFeed: Task<Void, Never>?
    private var pauseWatch: Task<Void, Never>?
    private var server: LoopbackHTTPServer?
    private var authenticator: BearerTokenAuthenticator?
    private var feed: Task<Void, Never>?
    /// The latest reconcile; each one waits for the previous, so overlapping changes apply in order.
    private var reconciling: Task<Void, Never>?
    private static let logger = Logger(subsystem: "app.tallhorn.features", category: "agents")
    static let keychainService = "app.tallhorn.mcp"
    static let keychainAccount = "http-token"

    public convenience init(
        workspace: WorkspaceModel, auditStore: AuditStore?, keychain: any KeychainClient,
        defaults: UserDefaults = .standard, presenter: any ConfirmationPresenter,
        activate: @escaping @MainActor () async -> Bool = { false },
        savedQueries: (any SavedQueryStore)? = nil, queryBuilder: QueryBuilderModel? = nil,
        dashboards: DashboardsModel? = nil
    ) {
        self.init(
            workspace: workspace, auditStore: auditStore, keychain: keychain, defaults: defaults, presenter: presenter,
            activate: activate, savedQueries: savedQueries, queryBuilder: queryBuilder, dashboards: dashboards,
            clock: ContinuousClock(), now: { Date() })
    }

    /// - Parameters:
    ///   - clock: drives the policy (limits, grants, lockouts) and how long the pause banner stays; tests pass a
    ///     `TestClock`.
    ///   - now: stamps the pause banner's end time.
    public init<C: Clock>(
        workspace: WorkspaceModel, auditStore: AuditStore?, keychain: any KeychainClient,
        defaults: UserDefaults = .standard, presenter: any ConfirmationPresenter,
        activate: @escaping @MainActor () async -> Bool = { false },
        savedQueries: (any SavedQueryStore)? = nil, queryBuilder: QueryBuilderModel? = nil,
        dashboards: DashboardsModel? = nil, clock: C, now: @escaping () -> Date
    ) where C.Duration == Duration {
        self.sleep = { try await clock.sleep(for: $0) }
        self.runtimeFactory = { host, store, onAudit, onPending in
            try host.makeRuntime(clock: clock, auditStore: store, onAudit: onAudit, onPending: onPending)
        }
        self.workspace = workspace
        self.savedQueries = savedQueries
        self.queryBuilder = queryBuilder
        self.dashboards = dashboards
        self.auditStore = auditStore
        // The retention period (MCP-41) is kept here, once per launch: nothing else drops old records.
        if let auditStore {
            Task {
                do { try await auditStore.purge() } catch {
                    Self.logger.error(
                        "Purging old audit records failed: \(String(describing: error), privacy: .private)")
                }
            }
        }
        self.auditLog = auditStore.map { store in
            AuditLogModel(
                store: store,
                connectionNames: { [weak workspace] in workspace?.connections.map { ($0.id, $0.profile.name) } ?? [] },
                clock: clock)
        }
        self.keychain = keychain
        self.defaults = defaults
        self.presenter = presenter
        self.activate = activate
        self.now = now
        self.preferences = AgentPreferences.load(from: defaults)
    }

    /// The URL clients connect to, while running.
    public var serverURL: URL? {
        guard case .running(let port) = status else { return nil }
        return URL(string: "http://127.0.0.1:\(port)/mcp")
    }

    /// What the sidebar's agent indicator shows: off unless the server is running, and a warning tint when any
    /// connection lets agents write.
    public var indicator: AgentIndicator {
        guard case .running = status else { return .off }
        let writable = workspace.connections.contains { $0.profile.agentLevel == .readWrite && !$0.profile.isReadOnly }
        return writable ? .readWrite : .readOnly
    }

    /// The Settings switch. Turning agents on asks first (MCP-01): what an agent reads leaves Bison for the AI app and
    /// the AI service behind it, so the user agrees to that explicitly (App Review guideline 5.1.2(i)). Turning
    /// agents off never asks.
    public func setEnabled(_ enabled: Bool) {
        if enabled {
            if !preferences.isEnabled { isAskingToEnable = true }
        } else {
            isAskingToEnable = false
            preferences.isEnabled = false
        }
    }

    /// The user allowed agents: they're turned on, then Bison asks to post notifications. Asking here, rather than
    /// at launch, ties the system prompt to the feature it's for.
    public func confirmEnable() async {
        guard isAskingToEnable else { return }
        isAskingToEnable = false
        preferences.isEnabled = true
        await requestNotificationPermission?()
    }

    /// The user declined: agents stay off.
    public func cancelEnable() {
        isAskingToEnable = false
    }

    /// Starts listening if agents are on, at app launch: configured clients must reach Bison whichever window opens
    /// first, or none (MCP-01).
    public func launch() {
        scheduleReconcile()
    }

    /// Starts, restarts or stops the server to match the preferences, after any change already in progress.
    public func apply() async {
        scheduleReconcile()
        await reconciling?.value
    }

    /// Waits for the start or stop already under way (tests).
    func settled() async {
        await reconciling?.value
    }

    /// A new bearer token; existing clients must be reconfigured (MCP-13 Regenerate). Approvals clients were given
    /// end with it: they were given to whoever held the old token.
    public func regenerateToken() {
        let fresh = BearerTokenAuthenticator.generateToken()
        do {
            try keychain.set(fresh, service: Self.keychainService, account: Self.keychainAccount)
        } catch {
            tokenProblem = Problem(
                title: String(
                    localized: "agentsHost.couldntSaveANew",
                    defaultValue: "Couldn't save a new token; the current one still works"),
                message: String(
                    localized: "agentsHost.theKeychainRefusedThe", defaultValue: "The Keychain refused the change."),
                details: String(describing: error))
            return
        }
        tokenProblem = nil
        token = fresh
        authenticator?.setTokens(["http": fresh])
        runtime?.revokeGrants()
    }

    private func scheduleReconcile() {
        let previous = reconciling
        reconciling = Task {
            await previous?.value
            await reconcile()
        }
    }

    private func reconcile() async {
        guard preferences.isEnabled else { return await stop() }
        if case .running(let port) = status, preferences.port == port || (preferences.port == 0 && runsAutomatic) {
            return
        }
        // Includes switching back to automatic from a port the user chose: that one isn't kept as automatic.
        await stop()
        await start()
    }

    /// Starts the listener on the chosen port or, in automatic mode, on the one it had last time.
    ///
    /// When that one is in use, another program is listening exactly where clients send their requests (and token).
    /// It may have collected the token, so the move comes with a new one, made before the new port accepts anything,
    /// and `portMove` says clients need setting up again. Any other failure fails the start and keeps the port.
    private func startListener(
        _ mcp: MCPServer, authenticator: BearerTokenAuthenticator
    ) async throws -> LoopbackHTTPServer {
        func listener(_ port: UInt16) -> LoopbackHTTPServer {
            LoopbackHTTPServer(
                configuration: LoopbackHTTPServer.Configuration(port: port), server: mcp, authenticator: authenticator)
        }
        guard preferences.port == 0 else {
            let server = listener(preferences.port)
            try await server.start()
            runsAutomatic = false
            return server
        }
        let remembered = preferences.automaticPort
        let asked = listener(remembered)
        let server: LoopbackHTTPServer
        do {
            try await asked.start()
            server = asked
        } catch {
            guard remembered != 0, case .addressInUse = error else { throw error }
            let fresh = BearerTokenAuthenticator.generateToken()
            try keychain.set(fresh, service: Self.keychainService, account: Self.keychainAccount)
            token = fresh
            authenticator.setTokens(["http": fresh])
            let moved = listener(0)
            try await moved.start()
            server = moved
            preferences.portMove = AgentPreferences.PortMove(from: remembered, to: moved.port)
            Self.logger.notice(
                "Agent port \(remembered, privacy: .public) was in use; moved to \(moved.port, privacy: .public)")
        }
        runsAutomatic = true
        if preferences.automaticPort != server.port { preferences.automaticPort = server.port }
        return server
    }

    /// The stored token, or a new one saved to the Keychain when there is none. A Keychain *error* is not "none":
    /// replacing a token Bison merely couldn't read would silently break every configured client.
    private func loadToken() throws -> String {
        if let stored = try keychain.get(service: Self.keychainService, account: Self.keychainAccount),
            !stored.isEmpty
        {
            return stored
        }
        let fresh = BearerTokenAuthenticator.generateToken()
        try keychain.set(fresh, service: Self.keychainService, account: Self.keychainAccount)
        return fresh
    }

    /// What the host keeps of the MCP runtime, without its clock type.
    private struct Runtime {
        let server: MCPServer
        let lockoutRemaining: @Sendable (String) -> Duration?
        let resetLockout: @Sendable (String) -> Void
        let revokeGrants: @Sendable () -> Void
    }

    private func start() async {
        guard let auditStore else {
            status = .failed(
                Problem(
                    title: String(
                        localized: "agentsHost.agentAccessNeedsSaved", defaultValue: "Agent access needs saved settings"
                    ),
                    message: String(
                        localized: "agentsHost.bisonCouldntOpenIts",
                        defaultValue: "Tallhorn couldn't open its database, so it can't keep the audit log.")))
            return
        }
        do {
            token = try loadToken()
            tokenProblem = nil
        } catch {
            status = .failed(Self.keychainProblem(error))
            return
        }
        do {
            // Records arrive in order through one stream (a task per record could reorder the feed).
            let (records, sink) = AsyncStream.makeStream(of: AuditRecord.self)
            // What waits for the user, as one ordered stream of whole lists (MCP-42).
            let (pending, pendingSink) = AsyncStream.makeStream(of: [PendingConfirmation].self)
            let runtime = try runtimeFactory(self, auditStore, { sink.yield($0) }, { pendingSink.yield($0) })
            let authenticator = BearerTokenAuthenticator(tokens: ["http": token])
            let server = try await startListener(runtime.server, authenticator: authenticator)
            self.runtime = runtime
            self.server = server
            self.authenticator = authenticator
            feed = Task { [weak self] in
                for await record in records { self?.remember(record) }
            }
            pendingFeed = Task { [weak self] in
                for await list in pending { self?.showPending(list) }
            }
            status = .running(port: server.port)
            Self.logger.info("Agent access listening on 127.0.0.1:\(server.port, privacy: .public)")
        } catch {
            status = .failed(
                Problem(
                    title: String(
                        localized: "agentsHost.agentAccessCouldntStart", defaultValue: "Agent access couldn't start"),
                    message: String(
                        localized: "agentsHost.theLocalPortMay", defaultValue: "The local port may be in use."),
                    recoverySuggestion: String(
                        localized: "agentsHost.chooseAnotherPortOr",
                        defaultValue: "Choose another port, or leave it empty to pick one automatically."),
                    details: String(describing: error)))
        }
    }

    /// Builds the MCP runtime on `clock` and keeps what the host needs of it.
    private func makeRuntime<C: Clock>(
        clock: C, auditStore: AuditStore, onAudit: @escaping @Sendable (AuditRecord) -> Void,
        onPending: @escaping @Sendable ([PendingConfirmation]) -> Void
    ) throws -> Runtime where C.Duration == Duration {
        let directory = WorkspaceDirectory(
            workspace: workspace,
            preferences: { [weak self] in
                self?.preferences ?? AgentPreferences()
            })
        let controller = WorkspaceAppController(
            driver: WorkspaceAppDriver(
                workspace: workspace, queryBuilder: queryBuilder, dashboards: dashboards, activate: activate))
        let runtime = try BisonMCPServerFactory.make(
            directory: directory, appController: controller, auditStore: auditStore, presenter: presenter,
            clock: clock, version: Self.appVersion, savedQueries: savedQueries,
            onLockout: { [weak self] principal in
                Task { @MainActor in self?.pause(principal) }
            },
            onAudit: onAudit,
            onAuditFailure: { [weak self] _ in
                Task { @MainActor in self?.droppedAuditRecords += 1 }
            },
            onPendingApprovals: onPending)
        let lockout = runtime.lockout
        let ledger = runtime.ledger
        return Runtime(
            server: runtime.server, lockoutRemaining: { lockout.remaining(for: $0) },
            resetLockout: { lockout.reset($0) }, revokeGrants: { ledger.revokeAll() })
    }

    /// Detaches the server before waiting for it to drain, so nothing observes a half-stopped state.
    private func stop() async {
        let running = server
        // Refuse what's still arriving on open connections at once (the listener's grace period would otherwise
        // keep serving a busy one after agents were turned off), and cancel what's in flight.
        runtime?.server.shutdown()
        server = nil
        authenticator = nil
        runtime = nil
        feed?.cancel()
        feed = nil
        pendingFeed?.cancel()
        pendingFeed = nil
        pendingApprovals = []
        pauseWatch?.cancel()
        pauseWatch = nil
        pausedClient = nil
        status = .off
        await running?.stop()
    }

    /// Lifts a pause early: the user trusts the client again (MCP-24).
    public func resumePausedClient() {
        guard let paused = pausedClient else { return }
        runtime?.resetLockout(paused.key)
        pauseWatch?.cancel()
        pausedClient = nil
    }

    /// Hides the banner; the pause itself runs its course.
    public func dismissPausedClient() {
        pauseWatch?.cancel()
        pausedClient = nil
    }

    private func pause(_ principal: Principal) {
        // A self-reported name is marked unverified: any client holding the token can claim to be another, and the
        // pause (and lifting it) applies to the token, not the name.
        let name = Self.clientLabel(principal)
        let key = principal.key
        pauseWatch?.cancel()
        pauseWatch = Task { [weak self] in await self?.followPause(key: key, clientName: name) }
    }

    /// Shows the banner for as long as `key` is really paused: its end comes from the lockout, which is read again
    /// when that time arrives, so a pause that was extended keeps the banner and one that was lifted removes it.
    private func followPause(key: String, clientName: String) async {
        while !Task.isCancelled, let remaining = runtime?.lockoutRemaining(key) {
            let seconds = Double(remaining.components.seconds) + Double(remaining.components.attoseconds) / 1e18
            pausedClient = PausedClient(clientName: clientName, until: now().addingTimeInterval(seconds), key: key)
            do {
                try await sleep(remaining)
            } catch {
                return
            }
        }
        if !Task.isCancelled, pausedClient?.key == key { pausedClient = nil }
    }

    private func showPending(_ list: [PendingConfirmation]) {
        pendingApprovals = list.map { confirmation in
            PendingApproval(
                id: confirmation.id, clientName: Self.clientLabel(confirmation.principal),
                // Only the title is shown here: preparing the whole prompt would scan its operation, which can run to
                // megabytes, on the main actor at every change.
                title: confirmation.request.displayTitle, startedAt: confirmation.since)
        }
    }

    /// A client as the pause banner and the pending rows name it: its self-reported name and version, marked
    /// "(unverified)" in the user's language unless a transport verified it.
    static func clientLabel(_ principal: Principal) -> String {
        let name = principal.displayClient
        guard !principal.isVerified else { return name }
        return String(localized: "agentsHost.unverifiedClient", defaultValue: "\(name) (unverified)")
    }

    private func remember(_ record: AuditRecord) {
        recentCalls.insert(record, at: 0)
        if recentCalls.count > 20 { recentCalls.removeLast(recentCalls.count - 20) }
        // An open Agent Activity window shows new calls as they come (MCP-41).
        auditLog?.recordsDidChange()
    }

    private static func keychainProblem(_ error: any Error) -> Problem {
        Problem(
            title: String(
                localized: "agentsHost.bisonCouldntUseIts", defaultValue: "Tallhorn couldn't use its agent access token"
            ),
            message: String(
                localized: "agentsHost.theKeychainRefusedAccess",
                defaultValue: "The Keychain refused access, so agent access stays off."),
            recoverySuggestion: String(
                localized: "agentsHost.unlockYourMacsLogin",
                defaultValue: "Unlock your Mac's login keychain, then try again."),
            details: String(describing: error))
    }

    static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0"
    }
}

/// Connections and clients as agents see them (policy decides what's visible).
///
/// Only agents use it (the MCP layer's tools, its policy and its audit log), so every call runs as the agent's, whoever
/// makes it: what it connects never asks the user about an SSH server's key (CONN-16).
final class WorkspaceDirectory: ConnectionDirectory {
    private let workspace: WorkspaceModel
    private let preferences: @MainActor () -> AgentPreferences

    init(workspace: WorkspaceModel, preferences: @escaping @MainActor () -> AgentPreferences) {
        self.workspace = workspace
        self.preferences = preferences
    }

    // The protocol's requirements are nonisolated, so each hops to the main actor where the workspace lives.
    func connections() async -> [AgentConnection] {
        await ConnectInitiator.run(as: .agent) {
            await MainActor.run {
                let patterns = preferences().redactionPatterns
                return workspace.connections.map { node in
                    AgentConnection(
                        profile: node.profile, isConnected: node.state == .connected, redactedFieldPatterns: patterns)
                }
            }
        }
    }

    func client(for connectionID: String) async throws -> any DatabaseClient {
        try await ConnectInitiator.run(as: .agent) { try await agentsClient(for: connectionID) }
    }

    private func agentsClient(for connectionID: String) async throws -> any DatabaseClient {
        guard let id = UUID(uuidString: connectionID) else {
            throw Problem(
                title: String(localized: "agentsHost.unknownConnection", defaultValue: "Unknown connection"),
                message: String(
                    localized: "agentsHost.callListConnectionsFor",
                    defaultValue: "Call list_connections for the connections you can use."))
        }
        if let client = await MainActor.run(body: { workspace.client(for: id) }) { return client }
        // Concurrent calls share one connection attempt (WorkspaceModel.connect joins it). An agent's never asks the
        // user about an SSH server's key (CONN-16).
        await workspace.connect(id, initiator: .agent)
        if let client = await MainActor.run(body: { workspace.client(for: id) }) { return client }
        let failure = await MainActor.run { () -> (any Error)? in
            guard let node = workspace.node(id), case .failed(let problem) = node.state else { return nil }
            // The SSH tunnel's problems name its server, user and files: agents get a sentence instead (MCP-36).
            if let text = node.agentFailureText { return ToolFailure(.appUnavailable, text) }
            return problem
        }
        if let failure { throw failure }
        throw Problem(
            title: String(localized: "agentsHost.couldntConnect", defaultValue: "Couldn't connect"),
            message: String(
                localized: "agentsHost.bisonCouldntOpenThis",
                defaultValue: "Tallhorn couldn't open this connection. Try again, or open it in Tallhorn."))
    }

    func settings() async -> AgentSettings {
        await ConnectInitiator.run(as: .agent) { await MainActor.run { preferences().agentSettings } }
    }
}

/// A request waiting for the user in the approval panel, or queued behind the one there.
public struct PendingApproval: Identifiable, Hashable, Sendable {
    public let id: UUID
    /// The self-reported name, marked "(unverified)" when no transport verified it.
    public let clientName: String
    /// The panel's title, for example "Allow Claude Code to delete 3 documents?".
    public let title: String
    public let startedAt: Date

    public init(id: UUID, clientName: String, title: String, startedAt: Date) {
        self.id = id
        self.clientName = clientName
        self.title = title
        self.startedAt = startedAt
    }
}
