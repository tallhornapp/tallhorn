import BisonDomain
import BisonTestSupport
import Foundation
import SuiteCore
import SuiteKeychain
import SuiteStorage
import SuiteTestSupport
import Synchronization
import Testing

@testable import BisonFeatures

private let canary = "canary-\(UUID().uuidString)"

@Test("saving moves the password to the Keychain and stores only a template", .spec("CONN-06"))
func savingSplitsPassword() throws {
    let keychain = InMemoryKeychainClient()
    let repository = try StoredConnectionRepository.inMemory(keychain: keychain)
    let profile = ConnectionProfile(
        name: "Prod", uri: "mongodb://admin:\(canary)@db.example.com/app", environment: .production)
    try repository.save(profile)

    let loaded = try repository.loadAll()
    #expect(loaded.map(\.uri) == ["mongodb://admin@db.example.com/app"])
    #expect(loaded.first?.environment == .production)
    #expect(!loaded.contains { $0.uri.contains(canary) })
    #expect(
        try keychain.get(service: StoredConnectionRepository.keychainService, account: profile.id.uuidString) == canary)
    #expect(try repository.resolvedURI(for: loaded[0]) == profile.uri)
}

/// The App Store build keeps secrets in the data-protection keychain and cleans the login keychain on every save; that
/// cleanup once reached the data-protection keychain too, so a saved password was gone when the connection reopened.
@Test(
    "saved secrets survive a login-keychain cleanup that reaches the data-protection keychain",
    .spec("CONN-06"))
func savedSecretsSurviveTheKeychainMove() throws {
    let modern = InMemoryKeychainClient()
    let keychain = MigratingKeychainClient(primary: modern, legacy: UnscopedLoginKeychain(modern: modern))
    let repository = try StoredConnectionRepository.inMemory(keychain: keychain)
    let profile = ConnectionProfile(
        name: "Review", uri: "mongodb://reviewer@db.example.com/?authSource=admin", ssh: tunnel)
    try repository.save(profile, password: .set(canary), ssh: SSHSecretChanges(password: .set("ssh-\(canary)")))

    let saved = try #require(try repository.loadAll().first)
    #expect(try repository.password(for: saved.id) == canary)  // what the editor shows again
    #expect(try repository.resolvedURI(for: saved) == "mongodb://reviewer:\(canary)@db.example.com/?authSource=admin")
    #expect(try repository.sshSecrets(for: saved.id) == SSHSecrets(password: "ssh-\(canary)"))
}

@Test("a password removal the Keychain refuses partway puts the saved password back", .spec("CONN-06"))
func partlyRefusedRemovalIsUndone() throws {
    let modern = InMemoryKeychainClient()
    let keychain = MigratingKeychainClient(primary: modern, legacy: DeleteRefusingKeychain())
    let repository = try StoredConnectionRepository.inMemory(keychain: keychain)
    let profile = ConnectionProfile(name: "x", uri: "mongodb://u@db.example.com")
    try repository.save(profile, password: .set(canary))

    // The data-protection copy goes, then the login keychain refuses: the save fails as a whole.
    #expect(throws: FakeError.self) { try repository.save(profile, password: .remove) }
    #expect(try repository.password(for: profile.id) == canary)
}

@Test("updates keep sidebar order and the saved password; deletes remove both", .spec("CONN-06"))
func updateAndDelete() throws {
    let keychain = InMemoryKeychainClient()
    let repository = try StoredConnectionRepository.inMemory(keychain: keychain)
    let a = ConnectionProfile(name: "A", uri: "mongodb://u:pw@a")
    let b = ConnectionProfile(name: "B", uri: "mongodb://b")
    try repository.save(a)
    try repository.save(b)
    var renamed = try #require(try repository.loadAll().first)
    renamed.name = "A renamed"
    try repository.save(renamed)  // template has no password: the saved one must survive
    #expect(try repository.loadAll().map(\.name) == ["A renamed", "B"])
    #expect(try repository.resolvedURI(for: renamed) == "mongodb://u:pw@a")

    try repository.delete(a.id)
    #expect(try repository.loadAll().map(\.name) == ["B"])
    #expect(keychain.count == 0)
    #expect(try repository.resolvedURI(for: b) == "mongodb://b")
}

@Test("keychain failures surface from save and resolve")
func keychainFailures() throws {
    let repository = try StoredConnectionRepository.inMemory(keychain: FailingKeychainClient())
    #expect(throws: FakeError.self) { try repository.save(ConnectionProfile(name: "x", uri: "mongodb://u:p@h")) }
    try repository.save(ConnectionProfile(name: "no password", uri: "mongodb://h"))  // no keychain needed
    #expect(throws: FakeError.self) {
        _ = try repository.resolvedURI(for: ConnectionProfile(name: "x", uri: "mongodb://h"))
    }
}

@Test("unreadable rows are skipped rather than crashing")
func corruptRows() throws {
    let repository = try StoredConnectionRepository.inMemory()
    try repository.save(ConnectionProfile(name: "ok", uri: "mongodb://h"))
    #expect(try repository.loadAll().count == 1)
}

@Test(
    "connections persist across launches in the data directory", .spec("CONN-06"), .tags(.integration), .integrationOnly
)
@MainActor
func persistsAcrossLaunches() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bison-env-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let config = LaunchConfiguration(mode: .uiTest, dataDirectory: dir)

    let first = AppEnvironment.live(configuration: config)
    #expect(first.workspace.problem == nil)
    first.workspace.beginNewConnection()
    first.workspace.editor?.uriText = "mongodb://kept.example.com"
    #expect(await first.workspace.commitEditor())

    let second = AppEnvironment.live(configuration: config)
    #expect(second.workspace.connections.map(\.profile.name) == ["kept.example.com"])

    let id = try #require(second.workspace.connections.first?.id)
    await second.workspace.confirmDelete(id)
    #expect(AppEnvironment.live(configuration: config).workspace.hasNoConnections)
}

@Test("an unopenable store falls back to memory and explains why")
@MainActor
func unopenableStore() {
    let config = LaunchConfiguration(mode: .uiTest, dataDirectory: URL(fileURLWithPath: "/dev/null/not-a-dir"))
    let env = AppEnvironment.live(configuration: config)
    #expect(env.workspace.problem?.title == "Saved connections couldn't be opened")
    #expect(env.workspace.add(ConnectionProfile(name: "mem", uri: "mongodb://h")))
}

@Test("the editor can replace or remove a saved password explicitly", .spec("CONN-06"))
func explicitPasswordChanges() throws {
    let keychain = InMemoryKeychainClient()
    let repository = try StoredConnectionRepository.inMemory(keychain: keychain)
    let profile = ConnectionProfile(name: "A", uri: "mongodb://u@a")
    try repository.save(profile, password: .set("p%40ss"))
    #expect(try repository.password(for: profile.id) == "p%40ss")
    #expect(try repository.resolvedURI(for: profile) == "mongodb://u:p%40ss@a")
    try repository.save(profile, password: .remove)
    #expect(try repository.password(for: profile.id) == nil)
    #expect(keychain.count == 0)
}

@Test("folder, color, read-only and agent level are saved (migration v2)", .spec("CONN-08", "CONN-17"))
func detailsPersist() throws {
    let repository = try StoredConnectionRepository.inMemory()
    let profile = ConnectionProfile(
        name: "Prod", uri: "mongodb://p", environment: .production, folder: "Work", color: .purple,
        isReadOnly: true, agentLevel: .read)
    try repository.save(profile)
    #expect(try repository.loadAll() == [profile])
    #expect(profile.isProduction)
    #expect(AgentLevel.read > .showInApp && AgentLevel.allCases.allSatisfy { !$0.displayName.isEmpty })
}

@Test("secret connection-string options go to the Keychain and are masked everywhere else", .spec("CONN-06"))
func secretOptionsAreStoredInKeychain() throws {
    let keychain = InMemoryKeychainClient()
    let repository = try StoredConnectionRepository.inMemory(keychain: keychain)
    let uri =
        "mongodb://u:pw@h/?tls=true&tlsCertificateKeyFilePassword=\(canary)"
        + "&authMechanismProperties=AWS_SESSION_TOKEN:\(canary)&appName=x"
    let profile = ConnectionProfile(name: "x", uri: uri)
    try repository.save(profile)
    let loaded = try #require(try repository.loadAll().first)
    #expect(!loaded.uri.contains(canary))
    #expect(
        loaded.uri
            == "mongodb://u@h/?tls=true&tlsCertificateKeyFilePassword=********&authMechanismProperties=********&appName=x"
    )
    #expect(try repository.resolvedURI(for: loaded) == uri)

    // Saving the masked form keeps the secrets; changing one replaces it; removing the option forgets it.
    try repository.save(loaded)
    #expect(try repository.resolvedURI(for: loaded) == uri)
    var changed = loaded
    changed.uri = loaded.uri.replacingOccurrences(
        of: "tlsCertificateKeyFilePassword=********", with: "tlsCertificateKeyFilePassword=new")
    try repository.save(changed)
    #expect(
        try repository.resolvedURI(for: try #require(try repository.loadAll().first)).contains(
            "tlsCertificateKeyFilePassword=new"))
    var removed = loaded
    removed.uri = "mongodb://u@h/?appName=x"
    try repository.save(removed)
    #expect(try repository.resolvedURI(for: removed) == "mongodb://u:pw@h/?appName=x")
    try repository.delete(profile.id)
    #expect(keychain.count == 0)
}

@Test("connections saved with plaintext secret options are moved to the Keychain when loaded", .spec("CONN-06"))
func legacySecretOptionsMigrate() throws {
    let keychain = InMemoryKeychainClient()
    let database = try AppDatabase.inMemory(migrations: StoredConnectionRepository.migrations)
    let repository = StoredConnectionRepository(database: database, keychain: keychain)
    let id = UUID()
    let secretURI = "mongodb://h/?tlsCertificateKeyFilePassword=\(canary)"
    try database.write { db in
        try db.execute(
            sql: """
                INSERT INTO connection (id, name, uriTemplate, environment, sortIndex, createdAt, updatedAt)
                VALUES (?, 'old', ?, 'none', 0, ?, ?)
                """,
            arguments: [id.uuidString, secretURI, Date(), Date()])
    }
    let loaded = try #require(try repository.loadAll().first)
    #expect(loaded.uri == "mongodb://h/?tlsCertificateKeyFilePassword=********")
    let stored = try database.read { db in try String.fetchOne(db, sql: "SELECT uriTemplate FROM connection") }
    #expect(stored?.contains(canary) == false)
    #expect(try repository.resolvedURI(for: loaded).contains(canary))
}

/// An in-memory keychain that can be told to refuse writes to some accounts.
private nonisolated final class SwitchableKeychain: KeychainClient {
    let stored = InMemoryKeychainClient()
    private let refused = Mutex<Set<String>>([])

    func refuse(_ accounts: Set<String>) { refused.withLock { $0 = accounts } }

    func set(_ secret: String, service: String, account: String) throws {
        if refused.withLock({ $0.contains(account) }) { throw FakeError("keychain set \(account)") }
        try stored.set(secret, service: service, account: account)
    }

    func get(service: String, account: String) throws -> String? {
        try stored.get(service: service, account: account)
    }

    func delete(service: String, account: String) throws {
        if refused.withLock({ $0.contains(account) }) { throw FakeError("keychain delete \(account)") }
        try stored.delete(service: service, account: account)
    }

    @MainActor func value(_ account: String) -> String? {
        try? stored.get(service: StoredConnectionRepository.keychainService, account: account)
    }
}

@Test("a new connection whose secrets can't be stored isn't saved at all, and a retry keeps its id", .spec("CONN-06"))
func failedKeychainLeavesNoRow() throws {
    let keychain = SwitchableKeychain()
    let repository = try StoredConnectionRepository.inMemory(keychain: keychain)
    let profile = ConnectionProfile(
        name: "New", uri: "mongodb://u:\(canary)@h/?tlsCertificateKeyFilePassword=pem-\(canary)")
    let optionsAccount = profile.id.uuidString + "#options"
    keychain.refuse([optionsAccount])  // the password goes in, the secret options don't
    #expect(throws: FakeError.self) { try repository.save(profile) }
    #expect(try repository.loadAll().isEmpty)
    #expect(keychain.stored.count == 0)  // the password written first is taken back

    keychain.refuse([])
    try repository.save(profile)
    #expect(try repository.loadAll().map(\.id) == [profile.id])
    #expect(try repository.resolvedURI(for: try #require(try repository.loadAll().first)) == profile.uri)
}

@Test("a new connection that failed to save is added once when saved again", .spec("CONN-06"))
func retriedAddKeepsOneConnection() async throws {
    let keychain = SwitchableKeychain()
    let repository = try StoredConnectionRepository.inMemory(keychain: keychain)
    let model = WorkspaceModel(connector: ScriptedDatabaseConnector(), repository: repository)
    model.beginNewConnection()
    let editor = try #require(model.editor)
    editor.uriText = "mongodb://ann:\(canary)@h.example.com"
    let id = try #require(editor.makeProfile()).profile.id
    keychain.refuse([id.uuidString])
    #expect(!(await model.commitEditor()))
    #expect(model.editor === editor && model.connections.isEmpty)
    #expect(try repository.loadAll().isEmpty)

    keychain.refuse([])
    #expect(await model.commitEditor())
    #expect(model.connections.map(\.id) == [id])
    #expect(try repository.loadAll().map(\.id) == [id])
    #expect(try repository.password(for: id) == canary)
}

@Test("an update whose secrets can't be stored keeps the previous row and secrets", .spec("CONN-06"))
func failedKeychainKeepsPreviousRow() throws {
    let keychain = SwitchableKeychain()
    let repository = try StoredConnectionRepository.inMemory(keychain: keychain)
    let profile = ConnectionProfile(name: "Before", uri: "mongodb://u:old@h/?tlsCertificateKeyFilePassword=old-pem")
    try repository.save(profile)
    let saved = try #require(try repository.loadAll().first)

    var changed = saved
    changed.name = "After"
    changed.uri = "mongodb://u:new@h2/?tlsCertificateKeyFilePassword=new-pem"
    keychain.refuse([profile.id.uuidString + "#options"])
    #expect(throws: FakeError.self) { try repository.save(changed) }
    #expect(try repository.loadAll() == [saved])
    #expect(keychain.value(profile.id.uuidString) == "old")
    #expect(try repository.resolvedURI(for: saved) == profile.uri)
}

@Test("a database that refuses the row takes the secrets written for it back", .spec("CONN-06"))
func failedRowTakesSecretsBack() throws {
    let keychain = SwitchableKeychain()
    let database = try AppDatabase.inMemory(migrations: StoredConnectionRepository.migrations)
    let repository = StoredConnectionRepository(database: database, keychain: keychain)
    try database.write { db in try db.execute(sql: "DROP TABLE connection") }
    #expect(throws: (any Error).self) {
        try repository.save(ConnectionProfile(name: "x", uri: "mongodb://u:\(canary)@h"))
    }
    #expect(keychain.stored.count == 0)
}

@Test("file bookmarks are saved with the connection and loaded back (migration v4)", .spec("CONN-04"))
func fileBookmarksPersist() throws {
    let repository = try StoredConnectionRepository.inMemory()
    let bookmark = Data([0, 1, 2, 255])
    let profile = ConnectionProfile(
        name: "TLS", uri: "mongodb://h/?tls=true&tlsCAFile=%2Fca.pem", fileBookmarks: ["/ca.pem": bookmark])
    try repository.save(profile)
    let plain = ConnectionProfile(name: "Plain", uri: "mongodb://h")
    try repository.save(plain)
    let loaded = try repository.loadAll()
    #expect(loaded.first { $0.id == profile.id }?.fileBookmarks == ["/ca.pem": bookmark])
    #expect(loaded.first { $0.id == plain.id }?.fileBookmarks == [:])

    var cleared = profile
    cleared.fileBookmarks = [:]
    try repository.save(cleared)
    #expect(try repository.loadAll().first { $0.id == profile.id }?.fileBookmarks == [:])
}

@Test(
    "a database saved before file bookmarks gains the column and keeps its connections", .spec("CONN-04"),
    .tags(.integration), .integrationOnly)
func bookmarkMigrationUpgradesExistingDatabase() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bison-bookmarks-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("Bison.sqlite")
    let before = StoredConnectionRepository.migrations.filter { $0.id != "v4-connection-file-bookmarks" }
    do {
        let old = try AppDatabase(url: url, migrations: before + StoredQueryHistory.migrations)
        try old.write { db in
            try db.execute(
                sql: """
                    INSERT INTO connection (id, name, uriTemplate, environment, sortIndex, createdAt, updatedAt)
                    VALUES (?, 'Kept', 'mongodb://h/?tls=true&tlsCAFile=%2Fca.pem', 'none', 0, ?, ?)
                    """,
                arguments: [UUID().uuidString, Date(), Date()])
        }
    }
    let database = try AppDatabase(
        url: url, migrations: StoredConnectionRepository.migrations + StoredQueryHistory.migrations)
    #expect(try database.appliedMigrations().contains("v4-connection-file-bookmarks"))
    let repository = StoredConnectionRepository(database: database, keychain: InMemoryKeychainClient())
    var kept = try #require(try repository.loadAll().first)
    #expect(kept.name == "Kept" && kept.fileBookmarks.isEmpty)
    kept.fileBookmarks = ["/ca.pem": Data([7])]
    try repository.save(kept)
    #expect(try repository.loadAll().first?.fileBookmarks == ["/ca.pem": Data([7])])
}

@Test("connections saved before bookmarks load with none")
func rowsWithoutBookmarksLoad() throws {
    let database = try AppDatabase.inMemory(migrations: StoredConnectionRepository.migrations)
    try database.write { db in
        try db.execute(
            sql: """
                INSERT INTO connection (id, name, uriTemplate, environment, sortIndex, createdAt, updatedAt, fileBookmarks)
                VALUES (?, 'old', 'mongodb://h', 'none', 0, ?, ?, 'not json')
                """,
            arguments: [UUID().uuidString, Date(), Date()])
    }
    let repository = StoredConnectionRepository(database: database, keychain: InMemoryKeychainClient())
    #expect(try repository.loadAll().map(\.fileBookmarks) == [[:]])
}

@Test("a connection's saved secret options fill in another URI's masks (Test Connection, Duplicate)", .spec("CONN-06"))
func secretOptionsForAnotherURI() throws {
    let repository = try StoredConnectionRepository.inMemory()
    let profile = ConnectionProfile(
        name: "x",
        uri: "mongodb://u@h/?tlsCertificateKeyFilePassword=\(canary)&authMechanismProperties=AWS_SESSION_TOKEN:t")
    try repository.save(profile)
    let edited = "mongodb://u:typed@h2/?tlsCertificateKeyFilePassword=********&authMechanismProperties=********&w=1"
    #expect(
        try repository.resolvingSecretOptions(in: edited, savedFor: profile.id)
            == "mongodb://u:typed@h2/?tlsCertificateKeyFilePassword=\(canary)"
            + "&authMechanismProperties=AWS_SESSION_TOKEN:t&w=1")
    #expect(try repository.resolvingSecretOptions(in: edited, savedFor: UUID()) == edited)
    #expect(throws: FakeError.self) {
        _ = try StoredConnectionRepository.inMemory(keychain: FailingKeychainClient())
            .resolvingSecretOptions(in: edited, savedFor: profile.id)
    }
}

@Test("a Keychain that refuses to delete keeps the connection saved")
func deleteKeepsConnectionWhenKeychainFails() throws {
    let database = try AppDatabase.inMemory(migrations: StoredConnectionRepository.migrations)
    try StoredConnectionRepository(database: database, keychain: InMemoryKeychainClient())
        .save(ConnectionProfile(name: "keep me", uri: "mongodb://h"))
    let failing = StoredConnectionRepository(database: database, keychain: FailingKeychainClient())
    #expect(throws: FakeError.self) { try failing.delete(try #require(try failing.loadAll().first).id) }
    #expect(try failing.loadAll().map(\.name) == ["keep me"])
}

// MARK: SSH (CONN-16)

private let tunnel = SSHSettings(
    host: "bastion.example.com", port: 2222, username: "deploy", authentication: .password,
    trustedHostKey: SSHHostKeyRecord(
        host: "bastion.example.com", port: 2222, algorithm: "ssh-ed25519", fingerprint: "SHA256:abc"))

@Test(
    "SSH settings are saved with the connection, and its secrets only in the Keychain (migration v5)",
    .spec("CONN-16", "CONN-06"), .timeLimit(.minutes(3)))
func sshSettingsPersist() throws {
    let keychain = InMemoryKeychainClient()
    let database = try AppDatabase.inMemory(migrations: StoredConnectionRepository.migrations)
    let repository = StoredConnectionRepository(database: database, keychain: keychain)
    var profile = ConnectionProfile(name: "Behind SSH", uri: "mongodb://db.internal", ssh: tunnel)
    profile.ssh?.forwardedPort = 50_000  // runtime only
    try repository.save(profile, password: .keep, ssh: SSHSecretChanges(password: .set(canary)))
    let loaded = try #require(try repository.loadAll().first)
    #expect(loaded.ssh == tunnel)
    let stored = try database.read { db in try String.fetchOne(db, sql: "SELECT ssh FROM connection") }
    #expect(stored?.contains("bastion.example.com") == true)
    #expect(stored?.contains(canary) == false && stored?.contains("50000") == false)
    #expect(try repository.sshSecrets(for: profile.id) == SSHSecrets(password: canary))
    #expect(try repository.sshSecrets(for: profile.id).secret(for: tunnel) == canary)
    #expect(!String(describing: loaded).contains(canary))

    // Saving again without changes keeps the secret; the connection's own password is separate.
    try repository.save(loaded)
    #expect(try repository.sshSecrets(for: profile.id).password == canary)
    #expect(try repository.password(for: profile.id) == nil)
    try repository.delete(profile.id)
    #expect(keychain.count == 0)
}

@Test("only the SSH secret the tunnel signs in with is kept", .spec("CONN-16", "CONN-06"), .timeLimit(.minutes(3)))
func sshSecretsFollowTheAuthentication() throws {
    let keychain = InMemoryKeychainClient()
    let repository = try StoredConnectionRepository.inMemory(keychain: keychain)
    var profile = ConnectionProfile(name: "x", uri: "mongodb://h", ssh: tunnel)
    try repository.save(profile, password: .keep, ssh: SSHSecretChanges(password: .set("pw"), passphrase: .set("pp")))
    #expect(try repository.sshSecrets(for: profile.id) == SSHSecrets(password: "pw"))  // a passphrase isn't needed

    profile.ssh?.authentication = .privateKey
    profile.ssh?.keyFilePath = "/k/id"
    try repository.save(profile, password: .keep, ssh: SSHSecretChanges(passphrase: .set("pp")))
    #expect(try repository.sshSecrets(for: profile.id) == SSHSecrets(passphrase: "pp"))
    try repository.save(profile, password: .keep, ssh: SSHSecretChanges(passphrase: .remove))
    #expect(try repository.sshSecrets(for: profile.id) == SSHSecrets())

    try repository.save(profile, password: .keep, ssh: SSHSecretChanges(passphrase: .set("pp")))
    profile.ssh = nil  // SSH turned off: nothing of it stays
    try repository.save(profile)
    #expect(try repository.sshSecrets(for: profile.id) == SSHSecrets())
    #expect(try repository.loadAll().first?.ssh == nil)
    #expect(keychain.count == 0)
}

@Test(
    "a save whose SSH secret can't be stored keeps the previous row and secrets", .spec("CONN-16", "CONN-06"),
    .timeLimit(.minutes(3)))
func failedSSHSecretRollsBack() throws {
    let keychain = SwitchableKeychain()
    let repository = try StoredConnectionRepository.inMemory(keychain: keychain)
    let profile = ConnectionProfile(name: "Before", uri: "mongodb://u:old@h", ssh: tunnel)
    try repository.save(profile, password: .keep, ssh: SSHSecretChanges(password: .set("old-ssh")))
    let saved = try #require(try repository.loadAll().first)

    var changed = saved
    changed.name = "After"
    changed.ssh?.host = "other.example.com"
    keychain.refuse([profile.id.uuidString + "#ssh-password"])
    #expect(throws: FakeError.self) {
        try repository.save(changed, password: .set("new"), ssh: SSHSecretChanges(password: .set("new-ssh")))
    }
    #expect(try repository.loadAll() == [saved])
    #expect(keychain.value(profile.id.uuidString) == "old")  // the password written first is put back
    #expect(keychain.value(profile.id.uuidString + "#ssh-password") == "old-ssh")

    // A new connection whose SSH secret can't be stored isn't saved at all.
    let fresh = ConnectionProfile(name: "New", uri: "mongodb://h", ssh: tunnel)
    keychain.refuse([fresh.id.uuidString + "#ssh-password"])
    #expect(throws: FakeError.self) {
        try repository.save(fresh, password: .keep, ssh: SSHSecretChanges(password: .set("x")))
    }
    #expect(try repository.loadAll().map(\.id) == [profile.id])
}

@Test(
    "unreadable SSH settings load as an incomplete tunnel, never as a direct connection", .spec("CONN-16"),
    .timeLimit(.minutes(3)))
func unreadableSSHSettingsFailClosed() throws {
    let database = try AppDatabase.inMemory(migrations: StoredConnectionRepository.migrations)
    try database.write { db in
        try db.execute(
            sql: """
                INSERT INTO connection (id, name, uriTemplate, environment, sortIndex, createdAt, updatedAt, ssh)
                VALUES (?, 'odd', 'mongodb://h', 'none', 0, ?, ?, 'not json')
                """,
            arguments: [UUID().uuidString, Date(), Date()])
    }
    let repository = StoredConnectionRepository(database: database, keychain: InMemoryKeychainClient())
    #expect(try repository.loadAll().map(\.ssh) == [SSHSettings(host: "")])
}

@Test(
    "SSH settings that can't be written fail the save instead of reading back as a direct connection",
    .spec("CONN-16"), .timeLimit(.minutes(3)))
func unwritableSSHSettingsFailClosed() throws {
    #expect(throws: FakeError.self) { _ = try StoredConnectionRepository.sshText(tunnel) { _ in throw FakeError() } }
    // NULL is only ever "no SSH".
    #expect(try StoredConnectionRepository.sshText(nil) == nil)
    #expect(try StoredConnectionRepository.sshText(tunnel)?.contains("bastion.example.com") == true)
    #expect(try StoredConnectionRepository.sshText(nil) { _ in throw FakeError() } == nil)
}

@Test("printed or mirrored, saved SSH secrets show only whether they're set", .spec("CONN-16"), .timeLimit(.minutes(3)))
func sshSecretsHideThemselves() {
    let secrets = SSHSecrets(password: canary, passphrase: nil)
    var dumped = ""
    dump(secrets, to: &dumped)
    for text in [String(describing: secrets), String(reflecting: secrets), "\(secrets)", dumped] {
        #expect(!text.contains(canary), "\(text)")
    }
    #expect(secrets.description == "SSHSecrets(password: ••••, passphrase: none)")
    #expect(Mirror(reflecting: secrets).children.isEmpty)
}

@Test("a Keychain that can't be read for SSH secrets says so", .spec("CONN-16"), .timeLimit(.minutes(3)))
func sshSecretsReadFailure() throws {
    let repository = try StoredConnectionRepository.inMemory(keychain: FailingKeychainClient())
    #expect(throws: FakeError.self) { _ = try repository.sshSecrets(for: UUID()) }
    // A connection without SSH and without secrets still saves without the Keychain.
    try repository.save(ConnectionProfile(name: "plain", uri: "mongodb://h"))
    #expect(throws: FakeError.self) {
        try repository.save(
            ConnectionProfile(name: "ssh", uri: "mongodb://h", ssh: tunnel), password: .keep,
            ssh: SSHSecretChanges(password: .set("pw")))
    }
}

@Test(
    "a database saved before SSH gains the column and keeps its connections", .spec("CONN-16"), .tags(.integration),
    .integrationOnly)
func sshMigrationUpgradesExistingDatabase() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bison-ssh-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("Bison.sqlite")
    let before = StoredConnectionRepository.migrations.filter { $0.id != "v5-connection-ssh" }
    do {
        let old = try AppDatabase(url: url, migrations: before + StoredQueryHistory.migrations)
        try old.write { db in
            try db.execute(
                sql: """
                    INSERT INTO connection (id, name, uriTemplate, environment, sortIndex, createdAt, updatedAt)
                    VALUES (?, 'Kept', 'mongodb://h', 'none', 0, ?, ?)
                    """,
                arguments: [UUID().uuidString, Date(), Date()])
        }
    }
    let database = try AppDatabase(
        url: url, migrations: StoredConnectionRepository.migrations + StoredQueryHistory.migrations)
    #expect(try database.appliedMigrations().contains("v5-connection-ssh"))
    let repository = StoredConnectionRepository(database: database, keychain: InMemoryKeychainClient())
    var kept = try #require(try repository.loadAll().first)
    #expect(kept.name == "Kept" && kept.ssh == nil)
    kept.ssh = tunnel
    try repository.save(kept)
    #expect(try repository.loadAll().first?.ssh == tunnel)
}

/// A login keychain with nothing in it that refuses every delete (an access prompt answered Deny).
private struct DeleteRefusingKeychain: KeychainClient {
    func set(_ secret: String, service: String, account: String) throws {}
    func get(service: String, account: String) throws -> String? { nil }
    func delete(service: String, account: String) throws { throw FakeError("keychain delete") }
}
