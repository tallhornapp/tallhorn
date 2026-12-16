import BisonDomain
import Foundation
import MCPPolicy

/// What the MCP layer knows about one saved connection. Deliberately has no URI, user name or
/// password: nothing here can leak a credential (MCP-36).
public struct AgentConnection: Sendable, Hashable {
    /// Stable handle agents pass as `connection` (the profile's UUID string).
    public var id: String
    public var name: String
    /// The level the user chose in the connection's Agents tab (SPEC §6.2).
    public var level: AgentLevel
    public var isProduction: Bool
    /// Bison refuses every write on this connection (CONN-17).
    public var isReadOnly: Bool
    /// Whether Bison currently holds an open client for it.
    public var isConnected: Bool
    /// MCP-04: production is capped at Read unless the user raised it with a typed confirmation.
    /// The app sets this only after that confirmation; without it Read-write acts as Read.
    public var allowsProductionWrites: Bool
    /// Glob patterns of field names whose values are replaced with `[redacted]` (MCP-03).
    public var redactedFieldPatterns: [String]
    /// Host names and addresses of the deployment. Used only to scrub them out of error text
    /// (MCP-36); never returned to agents.
    public var hosts: [String]
    /// The databases agents may use (MCP-02); nil = every database.
    public var allowedDatabases: Set<String>?

    public init(
        id: String, name: String, level: AgentLevel, isProduction: Bool = false, isReadOnly: Bool = false,
        isConnected: Bool = false, allowsProductionWrites: Bool = false,
        redactedFieldPatterns: [String] = Redactor.commonSecretPatterns, hosts: [String] = [],
        allowedDatabases: Set<String>? = nil
    ) {
        self.allowedDatabases = allowedDatabases
        self.id = id
        self.name = name
        self.level = level
        self.isProduction = isProduction
        self.isReadOnly = isReadOnly
        self.isConnected = isConnected
        self.allowsProductionWrites = allowsProductionWrites
        self.redactedFieldPatterns = redactedFieldPatterns
        self.hosts = hosts
    }

    /// Builds the MCP view of a saved profile. `hosts` are the URI's, for error scrubbing only.
    ///
    /// Nothing of an SSH tunnel is among them: its failures never reach agents (they get a sentence naming only the
    /// connection), and scrubbing its names would only let an agent test guesses at them (and mangle ordinary words: a
    /// user named "admin" in "not authorized on admin").
    public init(
        profile: ConnectionProfile, isConnected: Bool, allowsProductionWrites: Bool = false,
        redactedFieldPatterns: [String] = Redactor.commonSecretPatterns
    ) {
        let hosts = profile.displayHost.split(separator: ",").map { host in
            String(host.prefix { $0 != ":" })
        }
        self.init(
            id: profile.id.uuidString, name: profile.name, level: profile.agentLevel,
            isProduction: profile.isProduction, isReadOnly: profile.isReadOnly, isConnected: isConnected,
            allowsProductionWrites: allowsProductionWrites, redactedFieldPatterns: redactedFieldPatterns,
            hosts: hosts.filter { !$0.isEmpty }, allowedDatabases: profile.agentDatabases.map(Set.init))
    }

    /// Whether agents may use `database` on this connection (MCP-02).
    public func allows(database: String) -> Bool {
        // Byte for byte, as MongoDB compares names: "café" in NFC and NFD are different databases, although Swift
        // strings call them equal.
        guard let allowedDatabases else { return true }
        let bytes = Array(database.utf8)
        return allowedDatabases.contains { Array($0.utf8) == bytes }
    }

    /// The level policy enforces: Blocked stays Blocked, and production without the explicit
    /// unlock is capped at Read (MCP-04).
    public var effectiveLevel: AgentLevel {
        if isProduction, !allowsProductionWrites, level > .read { return .read }
        return level
    }

    /// Whether agents can see the connection at all.
    public var isVisible: Bool { effectiveLevel >= .showInApp }

    /// Facts for `ConfirmationPolicy`, with the effective level.
    public var safetyFlags: ConnectionSafetyFlags {
        ConnectionSafetyFlags(
            environment: isProduction ? .production : .none, isReadOnly: isReadOnly, agentLevel: effectiveLevel)
    }
}

extension AgentLevel {
    /// The name agents see (`show_in_app`, `read`, `read_write`).
    public var agentName: String {
        switch self {
        case .blocked: "blocked"
        case .showInApp: "show_in_app"
        case .read: "read"
        case .readWrite: "read_write"
        }
    }
}

/// Limits on what one tool result may carry (MCP-32).
public struct ResultCaps: Sendable, Hashable {
    public static let hardMaximumDocuments = 500

    /// Documents per call when the agent doesn't pass `limit`.
    public var defaultDocuments: Int
    /// Largest `limit` accepted (at most 500).
    public var maxDocuments: Int
    /// UTF-8 bytes of document text per result.
    public var maxBytes: Int
    /// Characters of document text per result.
    public var maxCharacters: Int
    /// Server-side time limit of agent queries.
    public var maxTimeMS: Int32

    public init(
        defaultDocuments: Int = 50, maxDocuments: Int = 500, maxBytes: Int = 1_000_000, maxCharacters: Int = 40_000,
        maxTimeMS: Int32 = 15_000
    ) {
        self.maxDocuments = min(max(maxDocuments, 1), Self.hardMaximumDocuments)
        self.defaultDocuments = min(max(defaultDocuments, 1), self.maxDocuments)
        self.maxBytes = max(maxBytes, 1_024)
        self.maxCharacters = max(maxCharacters, 1_024)
        self.maxTimeMS = max(maxTimeMS, 1)
    }
}

/// Settings ▸ Agents, as the MCP layer needs them.
public struct AgentSettings: Sendable, Hashable {
    /// "Allow AI agents to use Bison" (MCP-01). Off by default.
    public var agentsEnabled: Bool
    /// When agent writes on non-production connections need approval (MCP-20).
    public var confirmation: AgentConfirmationSetting
    /// Field patterns redacted on every connection, in addition to each connection's own.
    public var redactionPatterns: [String]
    public var caps: ResultCaps
    /// MCP-25: updates and deletes affecting more documents than this are refused.
    public var affectedDocumentLimit: Int64
    /// "Share selected documents" for `get_current_selection`.
    public var shareSelectedDocuments: Bool
    /// "Advanced tools" (`suggest_indexes`, `create_index`, `run_aggregate_write`); not in this version.
    public var advancedToolsEnabled: Bool
    /// "Bring Bison to front when an agent opens something" (MCP-38). On by default.
    public var bringToFront: Bool

    public init(
        agentsEnabled: Bool = false, confirmation: AgentConfirmationSetting = .always,
        redactionPatterns: [String] = [], caps: ResultCaps = ResultCaps(),
        affectedDocumentLimit: Int64 = ConfirmationPolicy.defaultAgentAffectedDocumentLimit,
        shareSelectedDocuments: Bool = false, advancedToolsEnabled: Bool = false, bringToFront: Bool = true
    ) {
        self.agentsEnabled = agentsEnabled
        self.confirmation = confirmation
        self.redactionPatterns = redactionPatterns
        self.caps = caps
        self.affectedDocumentLimit = affectedDocumentLimit
        self.shareSelectedDocuments = shareSelectedDocuments
        self.advancedToolsEnabled = advancedToolsEnabled
        self.bringToFront = bringToFront
    }

    var confirmationPolicy: ConfirmationPolicy {
        ConfirmationPolicy(agentConfirmation: confirmation, agentAffectedDocumentLimit: affectedDocumentLimit)
    }

    /// The redactor for one connection: its own patterns plus the global ones.
    func redactor(for connection: AgentConnection) -> Redactor {
        var seen = Set<String>()
        let patterns = (connection.redactedFieldPatterns + redactionPatterns).filter { seen.insert($0).inserted }
        return Redactor(patterns: patterns)
    }
}

/// The app's saved connections and agent settings, as the MCP layer sees them. Implemented by the
/// app; `InMemoryConnectionDirectory` is the fake for tests.
public protocol ConnectionDirectory: Sendable {
    /// Every saved connection, Blocked ones included (the policy hides them).
    func connections() async -> [AgentConnection]
    /// An open client for the connection, connecting first if needed (as the agent: never asking the user anything).
    /// Errors should be `Problem`s, or `ToolFailure`s already written for agents, which tools pass on as they are.
    func client(for connectionID: String) async throws -> any DatabaseClient
    /// Current Settings ▸ Agents values.
    func settings() async -> AgentSettings
}

extension ConnectionDirectory {
    /// The connection with this id, if it exists (visible or not).
    func connection(_ id: String) async -> AgentConnection? {
        await connections().first { $0.id == id }
    }
}
