import BisonDomain
import BisonDriver
import Foundation
import Observation
import SuiteCore
import SuiteSSH

/// The connection editor (CONN-01…05, CONN-08, CONN-16, CONN-17): a connection string and a form that stay in sync
/// both ways, a separate password field (never shown in the URI), the SSH tunnel, and "Test Connection".
@Observable
public final class ConnectionEditorModel: Identifiable {
    public enum Mode: Hashable, Sendable {
        case new
        case edit(UUID)
    }

    public enum Section: String, CaseIterable, Sendable {
        case general, authentication, tls, ssh, advanced, agents
    }

    /// A file the SSH tunnel reads, chosen in a file panel.
    public enum SSHFile: Sendable, Hashable {
        case privateKey, config
    }

    public let id = UUID()
    public let mode: Mode
    public var section: Section = .general

    // MARK: Profile fields

    public var name: String
    public var environment: ConnectionEnvironment
    public var folder: String
    public var color: ConnectionColor
    public var isReadOnly: Bool
    public var agentLevel: AgentLevel
    /// MCP-02: agents may use only the databases in `agentDatabasesText` (otherwise every database).
    public var limitsAgentDatabases: Bool
    /// One database per line, or separated by commas.
    public var agentDatabasesText: String

    /// The list to save; nil when agents may use every database.
    public var agentDatabases: [String]? {
        guard limitsAgentDatabases else { return nil }
        var seen = Set<String>()
        // Any line break separates, a pasted list's "\r\n" too (one Character in Swift, so `== "\n"` misses it).
        return agentDatabasesText.split(whereSeparator: { $0.isNewline || $0 == "," })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// Why the agents' database list can't be saved: "Only These" with no names would shut agents out of every
    /// database without a word.
    public var agentDatabasesProblem: String? {
        guard effectiveAgentLevel != .blocked, agentDatabases?.isEmpty == true else { return nil }
        return String(
            localized: "connectionEditor.listAgentDatabases",
            defaultValue: "List the databases agents may use, or choose All Databases.")
    }

    // MARK: Connection string ⇄ form

    /// The parsed connection string, without its password. Form fields read and write it.
    public private(set) var uri: MongoURI
    /// The connection string as typed. Editing it re-parses; editing the form rewrites it.
    public var uriText: String {
        didSet {
            guard uriText != oldValue, !isRewritingText else { return }
            parseText()
        }
    }
    /// Why `uriText` doesn't parse, shown under the field. The form keeps the last valid values meanwhile.
    public private(set) var uriError: String?
    /// The password, decoded. Stored in the Keychain, never in the URI or the database.
    public var password: String
    public private(set) var hostsError: String?
    /// Bookmarks for the files the connection string names, by path (CONN-04): the saved ones, and files chosen here.
    public private(set) var fileBookmarks: [String: Data]
    /// The saved connection whose Keychain values stand behind this connection string's masked secret options
    /// (`********`): the connection being edited, or the one being duplicated.
    public let secretOptionsSource: UUID?

    // MARK: SSH tunnel (CONN-16)

    /// Whether the connection goes through an SSH tunnel.
    public var usesSSH: Bool
    /// The tunnel's settings; kept while SSH is off, so turning it back on restores them.
    public var ssh: SSHSettings
    /// The SSH password (password authentication), decoded. Stored in the Keychain.
    public var sshPassword: String
    /// The private key's passphrase (key authentication). Stored in the Keychain.
    public var sshPassphrase: String
    private let originalSSHSecrets: SSHSecrets
    /// The host key trusted when the editor opened, to tell a key forgotten here from one trusted meanwhile.
    public let trustedHostKeyWhenOpened: SSHHostKeyRecord?
    /// The SSH config file as last read, for what to say about it (`sshConfigNotes`); nil until it's read, or when it
    /// can't be.
    public private(set) var sshConfig: SSHConfigFile?

    private var isRewritingText = false
    private let originalPassword: String?
    /// The id a new connection is saved under: the same on every attempt, so a save retried after a failure updates
    /// one row instead of adding another.
    private let newConnectionID = UUID()

    // MARK: Test Connection

    public private(set) var testSteps: [ConnectionTestStep] = []
    public private(set) var isTesting = false
    /// What the last test connected with: results for other settings are out of date (QA F-M3-3).
    private var testedSettings: ConnectionSettings?
    /// Everything the form shows, as the editor opened.
    private var openingState: EditorState?

    /// The settings a test connects with: the connection string, its password and files, and the SSH tunnel.
    struct ConnectionSettings: Equatable {
        var uriText: String
        var password: String
        var fileBookmarks: [String: Data]
        var usesSSH: Bool
        var ssh: SSHSettings
        var sshPassword: String
        var sshPassphrase: String

        /// Without the SSH host key's trust: trusting a key during a test (or forgetting one) doesn't change what was
        /// tested (QA review R6: the first test of a new SSH connection read as outdated as soon as it trusted the
        /// key).
        var tested: ConnectionSettings {
            var copy = self
            copy.ssh.trustedHostKey = nil
            copy.ssh.hasUnreadableTrustedHostKey = false
            copy.ssh.forwardedPort = nil
            return copy
        }
    }

    /// Everything the form edits.
    struct EditorState: Equatable {
        var connection: ConnectionSettings
        var name: String
        var environment: ConnectionEnvironment
        var folder: String
        var color: ConnectionColor
        var isReadOnly: Bool
        var agentLevel: AgentLevel
        var limitsAgentDatabases: Bool
        var agentDatabasesText: String
    }

    var connectionSettings: ConnectionSettings {
        ConnectionSettings(
            uriText: uriText, password: password, fileBookmarks: fileBookmarks, usesSSH: usesSSH, ssh: ssh,
            sshPassword: sshPassword, sshPassphrase: sshPassphrase)
    }

    var editorState: EditorState {
        EditorState(
            connection: connectionSettings, name: name, environment: environment, folder: folder, color: color,
            isReadOnly: isReadOnly, agentLevel: agentLevel, limitsAgentDatabases: limitsAgentDatabases,
            agentDatabasesText: agentDatabasesText)
    }

    /// Whether anything was changed since the editor opened (quitting asks before discarding it).
    public var hasChanges: Bool { openingState.map { $0 != editorState } ?? false }

    /// The results on screen came from settings that have since changed: they say nothing about these ones.
    public var testResultsAreOutdated: Bool {
        guard let testedSettings, !testSteps.isEmpty else { return false }
        return testedSettings.tested != connectionSettings.tested
    }
    private var testTask: Task<Void, Never>?
    /// Counts tests started or cancelled: the steps of one superseded or cancelled are dropped, never shown in the
    /// newer one's list.
    private var testGeneration = 0

    /// A new connection: blank, or a copy of `secretOptionsSource` (its masked secrets, file bookmarks, SSH tunnel and
    /// SSH secrets, which the copy saves as its own).
    public init(
        uri: MongoURI = MongoURI(), secretOptionsSource: UUID? = nil, fileBookmarks: [String: Data] = [:],
        ssh: SSHSettings? = nil, sshSecrets: SSHSecrets = SSHSecrets()
    ) {
        mode = .new
        name = ""
        environment = .none
        folder = ""
        color = .none
        isReadOnly = false
        agentLevel = .blocked
        limitsAgentDatabases = false
        agentDatabasesText = ""
        self.uri = uri.redacted
        uriText = uri.redacted.string
        password = uri.password ?? ""
        originalPassword = nil
        self.secretOptionsSource = secretOptionsSource
        self.fileBookmarks = fileBookmarks
        usesSSH = ssh != nil
        self.ssh = ssh ?? SSHSettings(host: "")
        sshPassword = sshSecrets.password ?? ""
        sshPassphrase = sshSecrets.passphrase ?? ""
        originalSSHSecrets = SSHSecrets()
        trustedHostKeyWhenOpened = ssh?.trustedHostKey
        openingState = editorState
    }

    /// Editing a saved connection. `password` is the saved one (still percent-encoded, as the Keychain holds it);
    /// `sshSecrets` are the saved SSH password and passphrase.
    public init(
        editing profile: ConnectionProfile, password savedPassword: String?, sshSecrets: SSHSecrets = SSHSecrets()
    ) {
        usesSSH = profile.ssh != nil
        ssh = profile.ssh ?? SSHSettings(host: "")
        sshPassword = sshSecrets.password ?? ""
        sshPassphrase = sshSecrets.passphrase ?? ""
        originalSSHSecrets = sshSecrets
        trustedHostKeyWhenOpened = profile.ssh?.trustedHostKey
        mode = .edit(profile.id)
        name = profile.name
        environment = profile.environment
        folder = profile.folder ?? ""
        color = profile.color
        isReadOnly = profile.isReadOnly
        agentLevel = profile.agentLevel
        limitsAgentDatabases = profile.agentDatabases != nil
        agentDatabasesText = profile.agentDatabases?.joined(separator: "\n") ?? ""
        let parsed = (try? MongoURI(parsing: profile.uri)) ?? MongoURI()
        uri = parsed.redacted
        uriText = profile.uri
        let decoded = savedPassword.map { $0.removingPercentEncoding ?? $0 }
        password = decoded ?? ""
        originalPassword = decoded
        secretOptionsSource = profile.id
        fileBookmarks = profile.fileBookmarks
        if (try? MongoURI(parsing: profile.uri)) == nil { parseText() }
        openingState = editorState
    }

    private func parseText() {
        do {
            var parsed = try MongoURI(parsing: uriText)
            uriError = nil
            if let typed = parsed.password {
                // A pasted URI with a password: move it to the password field and out of the text.
                password = typed
                parsed.password = nil
                rewriteText(parsed)
            }
            uri = parsed
            hostsError = nil
        } catch {
            uriError = error.message
        }
    }

    private func rewriteText(_ uri: MongoURI) {
        isRewritingText = true
        uriText = uri.string
        isRewritingText = false
    }

    /// Applies a form edit and rewrites the connection string. An edit the parser would refuse (an option repeated
    /// in Other Options, a boolean libmongoc can't read) is explained under the field, as when typing the string.
    public func edit(_ change: (inout MongoURI) -> Void) {
        var copy = uri
        change(&copy)
        uri = copy
        rewriteText(copy)
        do {
            _ = try MongoURI(parsing: copy.string)
            uriError = nil
        } catch {
            uriError = error.message
        }
    }

    /// Names a file (with its bookmark when it was chosen in a file panel), or with nil, removes it.
    public func setFile(_ file: ConnectionFile, path: String?, bookmark: Data?) {
        edit { $0.setPath(path, of: file) }
        if let path, let bookmark { fileBookmarks[path] = bookmark }
    }

    /// The bookmarks to save: only those for files the connection string still names, and the SSH tunnel's files.
    public var currentFileBookmarks: [String: Data] {
        var paths = Set(uri.filePaths)
        if usesSSH { paths.formUnion(ssh.filePaths) }
        return fileBookmarks.filter { paths.contains($0.key) }
    }

    // MARK: SSH (CONN-16)

    /// Names (or with nil, removes) a file the tunnel reads, with its bookmark when it was chosen in a file panel.
    public func setSSHFile(_ file: SSHFile, path: String?, bookmark: Data?) {
        switch file {
        case .privateKey: ssh.keyFilePath = path
        case .config:
            // What was read was another file's.
            if path != ssh.configFilePath { sshConfig = nil }
            ssh.configFilePath = path
        }
        if let path, let bookmark { fileBookmarks[path] = bookmark }
    }

    /// The SSH config file's contents, read (through its bookmark) by whoever can read files.
    public func setSSHConfig(_ config: SSHConfigFile?) {
        sshConfig = config
    }

    /// What Bison doesn't do with the SSH config file for the server typed above (CONN-16): lines it doesn't follow,
    /// and a server that isn't one of the file's Hosts, which is then looked up as a host name. Notes only: they never
    /// keep the connection from being saved or tested.
    public var sshConfigNotes: [String] {
        guard usesSSH, ssh.configFilePath != nil, let sshConfig else { return [] }
        var notes: [String] = []
        let unsupported = sshConfig.unsupportedDirectives
        if !unsupported.isEmpty {
            notes.append(
                String(
                    localized: "connectionEditor.sshConfigUnsupported",
                    defaultValue:
                        "Tallhorn doesn't follow \(unsupported.formatted(.list(type: .or))) lines in this file."))
        }
        let host = ssh.host.trimmingCharacters(in: .whitespacesAndNewlines)
        if !host.isEmpty, !sshConfig.hasHostEntry(for: host) {
            notes.append(
                String(
                    localized: "connectionEditor.sshConfigNotAHost",
                    defaultValue: "“\(host)” isn't a Host in this file, so Tallhorn connects to it as a host name."))
        }
        return notes
    }

    /// The SSH port as typed: empty means the default (22, or the config file's).
    public var sshPortText: String {
        get { ssh.port.map(String.init) ?? "" }
        set {
            let digits = newValue.filter(\.isNumber)
            ssh.port = digits.isEmpty ? nil : Int(digits.prefix(6))
        }
    }

    /// A key the user trusted while testing: saved with the connection.
    public func trustHostKey(_ key: SSHHostKeyRecord) {
        ssh.trust(key)
    }

    /// Forgets the trusted host key, so the next connection asks about the server's key again: the deliberate way to
    /// accept a key that changed, or to replace one that can't be read.
    public func forgetHostKey() {
        ssh.forgetHostKey()
    }

    /// What keeps the tunnel from being used, or nil.
    public var sshProblem: String? {
        guard usesSSH else { return nil }
        if let refusal = SSHForwarding.refusal(for: uri) { return refusal.title }
        let host = ssh.host.trimmingCharacters(in: .whitespacesAndNewlines)
        if host.isEmpty {
            return String(localized: "connectionEditor.enterSSHHost", defaultValue: "Enter the SSH server's host name.")
        }
        // Said as the alias is typed, not only when Test or Connect fails (QA F-M3-2), like SRV through SSH above.
        if ssh.configFilePath != nil, let sshConfig, sshConfig.resolve(host).requiresProxy {
            return String(
                localized: "connectionEditor.sshNeedsProxy",
                defaultValue:
                    "“\(host)” is reached through another server (ProxyJump or ProxyCommand in the SSH config), which Tallhorn can't do. Enter a server Tallhorn can reach directly."
            )
        }
        if let port = ssh.port, !(1...65_535).contains(port) {
            return String(
                localized: "connectionEditor.sshPortRange", defaultValue: "The SSH port must be between 1 and 65535.")
        }
        if ssh.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, ssh.configFilePath == nil {
            return String(localized: "connectionEditor.enterSSHUser", defaultValue: "Enter the SSH user name.")
        }
        if ssh.authentication == .privateKey, ssh.keyFilePath == nil {
            return String(localized: "connectionEditor.chooseSSHKey", defaultValue: "Choose the private key file.")
        }
        return nil
    }

    /// What to know about this connection string through SSH before connecting, or nil.
    public var sshNote: String? {
        guard usesSSH else { return nil }
        if let refusal = SSHForwarding.refusal(for: uri) {
            return [refusal.message, refusal.recoverySuggestion].compactMap { $0 }.joined(separator: " ")
        }
        return SSHForwarding.note(for: uri)
    }

    /// Whether TLS through the tunnel would check the certificate against 127.0.0.1 (see `allowInvalidHostNames`).
    /// Not said for a connection string the tunnel refuses anyway.
    public var sshTLSChecksTunnelAddress: Bool {
        usesSSH && SSHForwarding.refusal(for: uri) == nil && SSHForwarding.tlsChecksTunnelAddress(uri)
    }

    /// The user's choice to let TLS accept a certificate for another host name, so it works through the tunnel. Never
    /// done for them.
    public func allowInvalidHostNames() {
        edit { $0.tlsAllowInvalidHostnames = true }
    }

    /// `~/.ssh` in the user's real home folder, where the SSH file panels open (the sandbox's own home is its
    /// container). Looked up once: the views read it on every update.
    public static let sshFolder: URL? = UserHomeDirectory.path.map {
        URL(fileURLWithPath: $0).appendingPathComponent(".ssh", isDirectory: true)
    }

    /// The SSH settings to save, trimmed; nil without SSH.
    var sshToSave: SSHSettings? {
        guard usesSSH else { return nil }
        var settings = ssh
        settings.host = settings.host.trimmingCharacters(in: .whitespacesAndNewlines)
        settings.username = settings.username.trimmingCharacters(in: .whitespacesAndNewlines)
        settings.forwardedPort = nil
        return settings
    }

    /// What to do with the saved SSH password and passphrase.
    public var sshSecretChanges: SSHSecretChanges {
        func change(_ typed: String, saved: String?) -> PasswordChange {
            if typed == (saved ?? "") { return .keep }
            return typed.isEmpty ? .remove : .set(typed)
        }
        return SSHSecretChanges(
            password: change(sshPassword, saved: originalSSHSecrets.password),
            passphrase: change(sshPassphrase, saved: originalSSHSecrets.passphrase))
    }

    /// The secret Test Connection signs in with: the typed password or passphrase.
    public var testSSHSecret: String? {
        let secret = ssh.authentication == .password ? sshPassword : sshPassphrase
        return secret.isEmpty ? nil : secret
    }

    /// Hosts as typed in the form: "a.example.com:27017, b.example.com".
    public var hostsText: String {
        get { uri.displayHosts }
        set {
            do {
                var probe = uri
                let text = newValue.replacingOccurrences(of: " ", with: "")
                probe.hosts = try MongoURI(parsing: "mongodb://\(text.isEmpty ? "_" : text)").hosts
                if text.isEmpty { probe.hosts = [] }
                guard !probe.hosts.isEmpty else {
                    hostsError = String(
                        localized: "connectionEditor.enterAtLeastOne", defaultValue: "Enter at least one host.")
                    return
                }
                if uri.isSRV, probe.hosts.count != 1 || probe.hosts[0].port != nil {
                    hostsError = String(
                        localized: "connectionEditor.srvConnectionStringsTake",
                        defaultValue: "SRV connection strings take one host name without a port.")
                    return
                }
                hostsError = nil
                edit { $0.hosts = probe.hosts }
            } catch {
                hostsError = error.message
            }
        }
    }

    /// Switching SRV drops ports (SRV) or restores the default port (non-SRV).
    public var isSRV: Bool {
        get { uri.isSRV }
        set {
            edit { uri in
                uri.isSRV = newValue
                if newValue {
                    uri.hosts = [MongoURI.Host(uri.hosts.first?.name ?? "cluster0.example.mongodb.net")]
                } else {
                    uri.hosts = uri.hosts.map { MongoURI.Host($0.name, port: $0.port ?? 27017) }
                }
            }
        }
    }

    public var username: String {
        get { uri.username ?? "" }
        set { edit { $0.username = newValue.isEmpty ? nil : newValue } }
    }

    /// Options without a form field, one `key=value` per line (CONN-02 "extra options"). An option whose value didn't
    /// change keeps its exact spelling: re-encoding it would turn a masked secret (`********`) into `%2A%2A…`, which
    /// saving must never take for a new secret.
    public var extraOptionsText: String {
        get { uri.extraOptions.map { "\($0.key)=\($0.value)" }.joined(separator: "\n") }
        set {
            let current = uri.extraOptions
            var extras: [MongoURI.Option] = []
            for line in newValue.split(whereSeparator: \.isNewline) {
                let pair = line.split(separator: "=", maxSplits: 1).map {
                    $0.trimmingCharacters(in: .whitespaces)
                }
                guard pair.count == 2, !pair[0].isEmpty else { continue }
                if let unchanged = current.first(where: { $0.key == pair[0] && $0.value == pair[1] }) {
                    extras.append(unchanged)
                    continue
                }
                var probe = MongoURI()
                probe.setOption(pair[0], pair[1])
                extras.append(contentsOf: probe.options)
            }
            edit { uri in
                let extraKeys = Set(current.map { $0.key.lowercased() })
                uri.options.removeAll { extraKeys.contains($0.key.lowercased()) }
                uri.options.append(contentsOf: extras)
            }
        }
    }

    // MARK: Validation and results

    public var validationMessage: String? {
        if let uriError { return uriError }
        if let hostsError { return hostsError }
        if uri.hosts.isEmpty {
            return String(localized: "connectionEditor.enterAtLeastOne", defaultValue: "Enter at least one host.")
        }
        return nil
    }

    /// Whether the connection string can be used.
    public var isValid: Bool { validationMessage == nil }

    /// Whether Test Connection can run: the connection string, and the SSH tunnel when there is one, are usable.
    public var canTest: Bool { isValid && sshProblem == nil }

    /// What keeps the connection from being saved, the connection string first.
    public var saveProblem: String? { validationMessage ?? sshProblem ?? agentDatabasesProblem }

    /// The message under the connection string, whichever section is open: what's wrong with the string, or else why
    /// the connection can't be saved, unless the SSH or Agents section already says it there.
    /// Options in the connection string that connecting would ignore, with the option a typo most likely meant.
    public var ignoredOptionsWarning: String? {
        // While the text doesn't parse, `uri` is still the last string that did: its options aren't the ones shown.
        guard uriError == nil else { return nil }
        let ignored = ConnectionStringCheck.ignoredOptions(in: uri)
        guard let first = ignored.first else { return nil }
        guard ignored.count == 1 else {
            let names = ignored.map { "“\($0.name)”" }.formatted(.list(type: .and))
            return String(
                localized: "connectionEditor.unknownOptions",
                defaultValue: "Tallhorn doesn't recognize these options: \(names). Connecting ignores them.")
        }
        let name = first.name
        guard let suggestion = first.suggestion else {
            return String(
                localized: "connectionEditor.unknownOption",
                defaultValue: "Tallhorn doesn't recognize the option “\(name)”: connecting ignores it.")
        }
        return String(
            localized: "connectionEditor.unknownOptionSuggestion",
            defaultValue:
                "Tallhorn doesn't recognize the option “\(name)”: connecting ignores it. Did you mean “\(suggestion)”?")
    }

    public var connectionStringMessage: String? {
        validationMessage ?? (section == .ssh ? nil : sshProblem) ?? (section == .agents ? nil : agentDatabasesProblem)
    }

    public var canSave: Bool { saveProblem == nil }

    public var title: String {
        switch mode {
        case .new: String(localized: "connectionEditor.newConnection", defaultValue: "New Connection")
        case .edit: String(localized: "connectionEditor.editConnection", defaultValue: "Edit Connection")
        }
    }

    /// The profile to save (credential-free) and what to do with the saved password.
    public func makeProfile() -> (profile: ConnectionProfile, password: PasswordChange)? {
        guard canSave else { return nil }
        let id: UUID =
            switch mode {
            case .new: newConnectionID
            case .edit(let id): id
            }
        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        let trimmedFolder = folder.trimmingCharacters(in: .whitespaces)
        var profile = ConnectionProfile(
            id: id, name: trimmedName, uri: uri.redacted.string, environment: environment,
            folder: trimmedFolder.isEmpty ? nil : trimmedFolder, color: color, isReadOnly: isReadOnly,
            agentLevel: effectiveAgentLevel, agentDatabases: agentDatabases, fileBookmarks: currentFileBookmarks,
            ssh: sshToSave)
        if trimmedName.isEmpty { profile.name = profile.displayHost }
        let change: PasswordChange
        if password == (originalPassword ?? "") {
            change = .keep
        } else if password.isEmpty {
            change = .remove
        } else {
            change = .set(MongoURI.encodeUserInfo(password))
        }
        return (profile, change)
    }

    /// The URI to test with (password included).
    var testURI: String {
        var full = uri
        if !password.isEmpty, full.username != nil { full.password = password }
        return full.string
    }

    /// What Test Connection connects with: the form's connection string with the password, the bookmarks of the files
    /// it reads, and the SSH tunnel. Masked secret options still need their saved values (see `PreparedTest`).
    public var testProfile: ConnectionProfile {
        ConnectionProfile(name: name, uri: testURI, fileBookmarks: currentFileBookmarks, ssh: sshToSave)
    }

    // MARK: Test Connection

    /// The profile ready to test (secrets filled in, files opened), and what to do once the test is over: called only
    /// after the connector's test has returned, with everything it opened closed, cancelled or not (so an SSH tunnel
    /// it went through stops, and frees its port, only then).
    public struct PreparedTest {
        public var profile: ConnectionProfile
        public var finish: @MainActor () async -> Void

        public init(profile: ConnectionProfile, finish: @escaping @MainActor () async -> Void = {}) {
            self.profile = profile
            self.finish = finish
        }
    }

    /// Thrown by `prepare` once the steps it reported say why the test stopped (a failed SSH step): they stay as they
    /// are.
    public struct TestStopped: Error {
        public init() {}
    }

    /// Runs Test Connection on `testProfile` as it is.
    public func runTest(using connector: any DatabaseConnector) async {
        await runTest(using: connector, prepare: Self.unprepared)
    }

    // A named function rather than a default argument: an async default-argument closure taking an isolated closure
    // crashed the Swift 6.3 runtime ("freed pointer was not the last allocation").
    private static func unprepared(
        _ profile: ConnectionProfile, _ report: @escaping @MainActor (ConnectionTestStep) -> Void
    ) async throws -> PreparedTest {
        PreparedTest(profile: profile)
    }

    /// Runs Test Connection on `testProfile`, after `prepare` has made it ready and reported any steps of its own (the
    /// SSH tunnel's); a failure to prepare is otherwise the Connect step's failure.
    ///
    /// Returns once the test is over: cancelled (`cancelTest`, another test, Save, closing the editor) it still waits
    /// for the connector to close what it opened, then for `PreparedTest.finish`.
    public func runTest(
        using connector: any DatabaseConnector,
        prepare:
            @escaping @MainActor (ConnectionProfile, _ report: @escaping @MainActor (ConnectionTestStep) -> Void)
            async throws -> PreparedTest
    ) async {
        guard canTest else { return }
        testTask?.cancel()
        testGeneration += 1
        let generation = testGeneration
        testSteps = []
        isTesting = true
        testedSettings = connectionSettings
        let profile = testProfile
        let report: @MainActor (ConnectionTestStep) -> Void = { [weak self] step in
            self?.record(step, generation: generation)
        }
        let task = Task {
            let prepared: PreparedTest
            do {
                prepared = try await prepare(profile, report)
            } catch is TestStopped {
                return
            } catch {
                report(ConnectionTestStep(.connect, .failed(Problem.unexpected(error))))
                return
            }
            // Structured: it returns once every pool it opened is closed, cancelled or not. Only then does what the
            // test went through go (an SSH tunnel waits for its own stop even in this cancelled task).
            await connector.test(prepared.profile) { step in report(step) }
            await prepared.finish()
        }
        testTask = task
        await task.value
        if testTask == task { isTesting = false }
    }

    /// Shows a step of test `generation`, in place of its earlier state or after the steps so far. A cancelled or
    /// superseded test's steps are dropped: they'd land in the newer test's list, or bring back a cancelled one.
    private func record(_ step: ConnectionTestStep, generation: Int) {
        guard generation == testGeneration else { return }
        if let index = testSteps.firstIndex(where: { $0.kind == step.kind }) {
            testSteps[index] = step
        } else {
            testSteps.append(step)
        }
    }

    /// Stops the test: its later steps are dropped, and a step still running wasn't reached (nothing keeps spinning).
    /// The test still closes what it opened, in the background.
    public func cancelTest() {
        testTask?.cancel()
        testTask = nil
        testGeneration += 1
        isTesting = false
        let notReached = String(localized: "connectionTester.notReached", defaultValue: "Not reached")
        testSteps = testSteps.map { step in
            step.status == .running ? ConnectionTestStep(step.kind, .skipped(notReached)) : step
        }
    }

    /// Overall outcome of the last test: nil while none ran or it's running.
    public var testSucceeded: Bool? {
        guard !isTesting, !testSteps.isEmpty else { return nil }
        return !testSteps.contains(where: \.isFailure)
    }

    // MARK: Agents (MCP-01, MCP-04)

    /// Levels offered for this connection: production is capped at Read (MCP-04).
    public var availableAgentLevels: [AgentLevel] {
        environment == .production ? AgentLevel.allCases.filter { $0 <= .read } : AgentLevel.allCases
    }

    /// The level that will be saved (production caps anything above Read).
    public var effectiveAgentLevel: AgentLevel {
        environment == .production ? min(agentLevel, .read) : agentLevel
    }

}
