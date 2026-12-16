import BisonDomain
import Foundation
import GRDB
import SuiteKeychain
import SuiteStorage

/// Saved connections: profiles in the app database, passwords in the Keychain (CONN-06).
public protocol ConnectionRepository: Sendable {
    /// All saved profiles in sidebar order. URIs are credential-free templates.
    func loadAll() throws -> [ConnectionProfile]
    /// Inserts or updates a profile. A password in `profile.uri` is moved to the Keychain; otherwise `password`
    /// says whether to keep, replace or remove the saved one, and `ssh` the same for the SSH password and key
    /// passphrase (CONN-16). Only the SSH secret the profile's tunnel uses is kept.
    func save(_ profile: ConnectionProfile, password: PasswordChange, ssh: SSHSecretChanges) throws
    /// The saved password (for the connection editor), if any.
    func password(for id: UUID) throws -> String?
    /// The saved SSH password and key passphrase (for the connection editor and the tunnel).
    func sshSecrets(for id: UUID) throws -> SSHSecrets
    /// Removes the profile and its saved secrets.
    func delete(_ id: UUID) throws
    /// The URI to actually connect with: the template with its saved password put back.
    func resolvedURI(for profile: ConnectionProfile) throws -> String
    /// `uri` with its masked secret options filled in from what's saved for connection `id`: Test Connection on an
    /// edited connection, and a duplicate, use the saved values before anything is saved for them.
    func resolvingSecretOptions(in uri: String, savedFor id: UUID) throws -> String
}

/// What to do with a connection's saved password on save.
public enum PasswordChange: Sendable, Hashable {
    case keep
    case set(String)
    case remove
}

/// What to do with a connection's saved SSH password and key passphrase on save (CONN-16).
public struct SSHSecretChanges: Sendable, Hashable {
    public var password: PasswordChange
    public var passphrase: PasswordChange

    public init(password: PasswordChange = .keep, passphrase: PasswordChange = .keep) {
        self.password = password
        self.passphrase = passphrase
    }

    public static let keep = SSHSecretChanges()
}

/// A connection's saved SSH secrets, from the Keychain.
public struct SSHSecrets: Sendable, Hashable {
    public var password: String?
    public var passphrase: String?

    public init(password: String? = nil, passphrase: String? = nil) {
        self.password = password
        self.passphrase = passphrase
    }

    /// The one `settings` sign in with: the password, or the key's passphrase.
    public func secret(for settings: SSHSettings) -> String? {
        settings.authentication == .password ? password : passphrase
    }
}

/// Printed or mirrored (logs, `dump`, a debugger), the secrets show only whether they're set.
extension SSHSecrets: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String {
        "SSHSecrets(password: \(password == nil ? "none" : "••••"), passphrase: \(passphrase == nil ? "none" : "••••"))"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

extension ConnectionRepository {
    /// Saves, keeping the saved password unless the URI carries a new one.
    public func save(_ profile: ConnectionProfile) throws { try save(profile, password: .keep) }

    /// Saves, keeping the saved SSH secrets.
    public func save(_ profile: ConnectionProfile, password: PasswordChange) throws {
        try save(profile, password: password, ssh: .keep)
    }
}

public final class StoredConnectionRepository: ConnectionRepository {
    public static let keychainService = "com.bison.connection"

    private let database: AppDatabase
    private let keychain: any KeychainClient

    public init(database: AppDatabase, keychain: any KeychainClient) {
        self.database = database
        self.keychain = keychain
    }

    /// Opens (or creates) the repository's database at `url`.
    public convenience init(url: URL, keychain: any KeychainClient) throws {
        self.init(database: try AppDatabase(url: url, migrations: Self.migrations), keychain: keychain)
    }

    public static func inMemory(keychain: any KeychainClient = InMemoryKeychainClient()) throws
        -> StoredConnectionRepository
    {
        StoredConnectionRepository(database: try .inMemory(migrations: migrations), keychain: keychain)
    }

    public static let migrations = [
        AppDatabase.Migration("v1-connection") { db in
            try db.create(table: "connection") { t in
                t.primaryKey("id", .text)
                t.column("name", .text).notNull()
                t.column("uriTemplate", .text).notNull()
                t.column("environment", .text).notNull()
                t.column("sortIndex", .integer).notNull()
                t.column("createdAt", .datetime).notNull()
                t.column("updatedAt", .datetime).notNull()
            }
        },
        AppDatabase.Migration("v2-connection-details") { db in
            try db.alter(table: "connection") { t in
                t.add(column: "folder", .text)
                t.add(column: "color", .text).notNull().defaults(to: ConnectionColor.none.rawValue)
                t.add(column: "readOnly", .boolean).notNull().defaults(to: false)
                t.add(column: "agentLevel", .text).notNull().defaults(to: AgentLevel.blocked.rawValue)
            }
        },
        AppDatabase.Migration("v3-agent-databases") { db in
            // One database name per line; NULL = agents may use every database (MCP-02).
            try db.alter(table: "connection") { t in t.add(column: "agentDatabases", .text) }
        },
        AppDatabase.Migration("v4-connection-file-bookmarks") { db in
            // Security-scoped bookmarks for the CA and client certificate files, as JSON {path: base64}; NULL = none.
            try db.alter(table: "connection") { t in t.add(column: "fileBookmarks", .text) }
        },
        AppDatabase.Migration("v5-connection-ssh") { db in
            // The SSH tunnel (CONN-16) as JSON, without secrets; NULL = connect directly.
            try db.alter(table: "connection") { t in t.add(column: "ssh", .text) }
        },
    ]

    /// SSH settings that can't be read come back incomplete, never as none: a connection saved with a tunnel must not
    /// start connecting directly (an incomplete tunnel refuses to open and says what's missing).
    nonisolated static func sshSettings(_ text: String?) -> SSHSettings? {
        guard let text else { return nil }
        return (try? JSONDecoder().decode(SSHSettings.self, from: Data(text.utf8))) ?? SSHSettings(host: "")
    }

    /// The SSH settings as saved. NULL means "connect directly", so it's written only for a connection without SSH:
    /// settings that can't be encoded fail the save rather than turn into it.
    nonisolated static func sshText(_ settings: SSHSettings?) throws -> String? {
        try sshText(settings) { try sortedEncoder.encode($0) }
    }

    nonisolated static func sshText(_ settings: SSHSettings?, encode: (SSHSettings) throws -> Data) throws -> String? {
        guard let settings else { return nil }
        return String(decoding: try encode(settings), as: UTF8.self)
    }

    /// Database names are stored one per line (they can't contain a newline).
    nonisolated static func databaseList(_ text: String) -> [String] {
        text.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
    }

    /// Bookmarks are stored as a JSON object of base64 strings; unreadable text loads as none (the files are chosen
    /// again), rather than hiding the connection.
    nonisolated static func fileBookmarks(_ text: String?) -> [String: Data] {
        guard let text, let data = text.data(using: .utf8) else { return [:] }
        return (try? JSONDecoder().decode([String: Data].self, from: data)) ?? [:]
    }

    nonisolated static func fileBookmarksText(_ bookmarks: [String: Data]) -> String? {
        guard !bookmarks.isEmpty, let data = try? Self.sortedEncoder.encode(bookmarks) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private nonisolated static var sortedEncoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return encoder
    }

    public func loadAll() throws -> [ConnectionProfile] {
        let profiles = try database.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM connection ORDER BY sortIndex, createdAt").compactMap {
                row -> ConnectionProfile? in
                guard let id = UUID(uuidString: row["id"]) else { return nil }
                return ConnectionProfile(
                    id: id, name: row["name"], uri: row["uriTemplate"],
                    environment: ConnectionEnvironment(rawValue: row["environment"]) ?? .none,
                    folder: row["folder"], color: ConnectionColor(rawValue: row["color"]) ?? .none,
                    isReadOnly: row["readOnly"], agentLevel: AgentLevel(rawValue: row["agentLevel"]) ?? .blocked,
                    agentDatabases: (row["agentDatabases"] as String?).map(Self.databaseList),
                    fileBookmarks: Self.fileBookmarks(row["fileBookmarks"]), ssh: Self.sshSettings(row["ssh"]))
            }
        }
        // Connections saved before secret options went to the Keychain: move them now (once; afterwards they're
        // masked). If the Keychain refuses, the connection still loads and the next save tries again.
        return profiles.map { profile in
            guard !ConnectionString.extractingSecretOptions(from: profile.uri).secrets.isEmpty else { return profile }
            var migrated = profile
            migrated.uri = ConnectionString.storedTemplate(from: profile.uri)
            return (try? save(profile, password: .keep)) == nil ? profile : migrated
        }
    }

    /// Secrets first, then the row; if either fails, the Keychain items already changed get their old values back.
    /// So a connection is never saved without its secrets (an update keeps its previous row and secrets), and a
    /// failed save leaves no secret behind that nothing refers to.
    public func save(_ profile: ConnectionProfile, password change: PasswordChange, ssh: SSHSecretChanges) throws {
        let (withoutPassword, inURI) = ConnectionString.extractingPassword(from: profile.uri)
        let (template, newSecrets) = ConnectionString.extractingSecretOptions(from: withoutPassword)
        // Before any secret changes: a tunnel that can't be written fails the save, and leaves nothing to undo.
        let sshText = try Self.sshText(profile.ssh)
        var undo: [() -> Void] = []
        do {
            try saveSecrets(
                password: inURI.map(PasswordChange.set) ?? change, options: newSecrets,
                masked: ConnectionString.maskedSecretKeys(in: template), for: profile.id, undo: &undo)
            try saveSSHSecrets(ssh, for: profile, undo: &undo)
            try saveRow(profile, template: template, ssh: sshText)
        } catch {
            for restore in undo.reversed() { restore() }
            throw error
        }
    }

    private func saveRow(_ profile: ConnectionProfile, template: String, ssh: String?) throws {
        let now = Date()
        try database.write { db in
            let nextIndex = try Int.fetchOne(db, sql: "SELECT COALESCE(MAX(sortIndex) + 1, 0) FROM connection") ?? 0
            try db.execute(
                sql: """
                    INSERT INTO connection (id, name, uriTemplate, environment, sortIndex, createdAt, updatedAt,
                        folder, color, readOnly, agentLevel, agentDatabases, fileBookmarks, ssh)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(id) DO UPDATE SET
                        name = excluded.name, uriTemplate = excluded.uriTemplate,
                        environment = excluded.environment, updatedAt = excluded.updatedAt,
                        folder = excluded.folder, color = excluded.color, readOnly = excluded.readOnly,
                        agentLevel = excluded.agentLevel, agentDatabases = excluded.agentDatabases,
                        fileBookmarks = excluded.fileBookmarks, ssh = excluded.ssh
                    """,
                arguments: [
                    profile.id.uuidString, profile.name, template, profile.environment.rawValue,
                    nextIndex, now, now, profile.folder, profile.color.rawValue, profile.isReadOnly,
                    profile.agentLevel.rawValue, profile.agentDatabases?.joined(separator: "\n"),
                    Self.fileBookmarksText(profile.fileBookmarks), ssh,
                ])
        }
    }

    /// Applies the password change and the secret options, appending to `undo` how to put back each item changed.
    private func saveSecrets(
        password change: PasswordChange, options newSecrets: [String: String], masked: Set<String>, for id: UUID,
        undo: inout [() -> Void]
    ) throws {
        switch change {
        case .keep: break
        case .set(let password): try write(password, account: id.uuidString, undo: &undo)
        case .remove: try write(nil, account: id.uuidString, undo: &undo)
        }
        // Masked options keep their stored values; options no longer in the URI are forgotten.
        guard !masked.isEmpty || !newSecrets.isEmpty else {
            // Nothing secret in this URI; clear a leftover entry if there is one (a connection without secret
            // options doesn't need the Keychain to save).
            try? write(nil, account: Self.optionsAccount(id), undo: &undo)
            return
        }
        let kept = try secretOptions(for: id).filter { masked.contains($0.key) }
        let secrets = kept.merging(newSecrets) { $1 }
        // Sorted, so the same secrets always encode the same way and an unchanged save leaves the item alone.
        let json = secrets.isEmpty ? nil : String(decoding: try Self.sortedEncoder.encode(secrets), as: UTF8.self)
        try write(json, account: Self.optionsAccount(id), undo: &undo)
    }

    /// Sets (or with nil, deletes) one Keychain item, remembering its old value.
    private func write(_ secret: String?, account: String, undo: inout [() -> Void]) throws {
        let service = Self.keychainService
        let previous = try keychain.get(service: service, account: account)
        guard previous != secret else { return }
        let keychain = keychain
        // Remembered before the change, so one that fails partway (a delete that removed one copy of two) is put
        // back too; setting the old value again is harmless when nothing changed.
        undo.append {
            if let previous {
                try? keychain.set(previous, service: service, account: account)
            } else {
                try? keychain.delete(service: service, account: account)
            }
        }
        if let secret {
            try keychain.set(secret, service: service, account: account)
        } else {
            try keychain.delete(service: service, account: account)
        }
    }

    /// The SSH secret the tunnel signs in with follows `changes`. The other one (or both, without SSH) isn't needed
    /// and goes, best effort like leftover secret options: a connection that needs no secret saves without the
    /// Keychain.
    private func saveSSHSecrets(_ changes: SSHSecretChanges, for profile: ConnectionProfile, undo: inout [() -> Void])
        throws
    {
        let id = profile.id
        let accounts = [
            (SSHSettings.Authentication.password, changes.password, Self.sshPasswordAccount(id)),
            (.privateKey, changes.passphrase, Self.sshPassphraseAccount(id)),
        ]
        for (authentication, change, account) in accounts {
            guard profile.ssh?.authentication == authentication else {
                try? write(nil, account: account, undo: &undo)
                continue
            }
            switch change {
            case .keep: break
            case .set(let secret): try write(secret, account: account, undo: &undo)
            case .remove: try write(nil, account: account, undo: &undo)
            }
        }
    }

    static func optionsAccount(_ id: UUID) -> String { id.uuidString + "#options" }
    static func sshPasswordAccount(_ id: UUID) -> String { id.uuidString + "#ssh-password" }
    static func sshPassphraseAccount(_ id: UUID) -> String { id.uuidString + "#ssh-passphrase" }

    /// Secret connection-string options (see `ConnectionString.isSecretOption`), from the Keychain.
    func secretOptions(for id: UUID) throws -> [String: String] {
        guard let json = try keychain.get(service: Self.keychainService, account: Self.optionsAccount(id)) else {
            return [:]
        }
        return (try? JSONDecoder().decode([String: String].self, from: Data(json.utf8))) ?? [:]
    }

    /// Secrets first: if the Keychain refuses, the connection is still there (and says so), rather than gone with
    /// its password left behind.
    public func delete(_ id: UUID) throws {
        for account in [
            id.uuidString, Self.optionsAccount(id), Self.sshPasswordAccount(id), Self.sshPassphraseAccount(id),
        ] {
            try keychain.delete(service: Self.keychainService, account: account)
        }
        try database.write { db in
            try db.execute(sql: "DELETE FROM connection WHERE id = ?", arguments: [id.uuidString])
        }
    }

    public func password(for id: UUID) throws -> String? {
        try keychain.get(service: Self.keychainService, account: id.uuidString)
    }

    public func sshSecrets(for id: UUID) throws -> SSHSecrets {
        SSHSecrets(
            password: try keychain.get(service: Self.keychainService, account: Self.sshPasswordAccount(id)),
            passphrase: try keychain.get(service: Self.keychainService, account: Self.sshPassphraseAccount(id)))
    }

    public func resolvingSecretOptions(in uri: String, savedFor id: UUID) throws -> String {
        ConnectionString.insertingSecretOptions(try secretOptions(for: id), into: uri)
    }

    public func resolvedURI(for profile: ConnectionProfile) throws -> String {
        let withOptions = ConnectionString.insertingSecretOptions(try secretOptions(for: profile.id), into: profile.uri)
        guard let password = try keychain.get(service: Self.keychainService, account: profile.id.uuidString) else {
            return withOptions
        }
        return ConnectionString.insertingPassword(password, into: withOptions)
    }
}
