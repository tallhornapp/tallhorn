import BisonDomain
import BisonFeatures
import BisonTestSupport
import Foundation
import SuiteCore
import SuiteKeychain
import SuiteSSH
import SuiteTestSupport
import Testing

@Test("the URI and the form stay in sync both ways", .spec("CONN-01", "CONN-02"))
func uriFormSync() {
    let editor = ConnectionEditorModel()
    editor.uriText = "mongodb://a:1,b:2/?replicaSet=rs0&w=majority"
    #expect(editor.uri.replicaSet == "rs0")
    #expect(editor.hostsText == "a:1, b:2")
    editor.edit { $0.replicaSet = "rs1" }
    #expect(editor.uriText == "mongodb://a:1,b:2/?replicaSet=rs1&w=majority")
    editor.hostsText = "c:3"
    #expect(editor.uriText.hasPrefix("mongodb://c:3/"))
    editor.username = "ann"
    #expect(editor.uriText.hasPrefix("mongodb://ann@c:3/"))
    editor.username = ""
    #expect(editor.uri.username == nil)
    editor.extraOptionsText = "w=1\nretryWrites=false\nbogus line\n=x"
    #expect(editor.uriText == "mongodb://c:3/?replicaSet=rs1&w=1&retryWrites=false")
    #expect(editor.extraOptionsText == "w=1\nretryWrites=false")
}

@Test("typing an invalid URI keeps the last valid form and explains the problem", .spec("CONN-01"))
func invalidTyping() {
    let editor = ConnectionEditorModel()
    editor.uriText = "mongodb://h:99999"
    #expect(editor.validationMessage?.contains("port") == true)
    #expect(!editor.isValid && editor.makeProfile() == nil)
    #expect(editor.uri.hosts == [MongoURI.Host("localhost", port: 27017)])
    editor.edit { $0.appName = "x" }  // a form edit rewrites the text and clears the error
    #expect(editor.isValid)
}

@Test("host field errors and SRV rules", .spec("CONN-02"))
func hostsField() {
    let editor = ConnectionEditorModel()
    editor.hostsText = ""
    #expect(editor.validationMessage == "Enter at least one host.")
    editor.hostsText = "a:notaport"
    #expect(editor.validationMessage?.contains("valid port") == true)
    editor.hostsText = "cluster0.example.net"
    editor.isSRV = true
    #expect(editor.uriText == "mongodb+srv://cluster0.example.net")
    editor.hostsText = "a, b"
    #expect(editor.validationMessage?.contains("one host name") == true)
    editor.hostsText = "cluster1.example.net"
    editor.isSRV = false
    #expect(editor.uriText == "mongodb://cluster1.example.net:27017")
}

@Test("a pasted password moves to the password field and out of the URI", .spec("CONN-06"))
func pastedPassword() throws {
    let editor = ConnectionEditorModel()
    editor.uriText = "mongodb://ann:p%40ss@h/"
    #expect(editor.password == "p@ss")
    #expect(editor.uriText == "mongodb://ann@h")
    let (profile, password) = try #require(editor.makeProfile())
    #expect(profile.uri == "mongodb://ann@h")
    #expect(password == .set("p%40ss"))
    #expect(profile.name == "h")
}

@Test("editing keeps, replaces or removes the saved password", .spec("CONN-06"))
func editPasswordChanges() throws {
    let saved = ConnectionProfile(
        name: "Prod", uri: "mongodb://ann@h", environment: .production, folder: "Work", agentLevel: .readWrite)
    let editor = ConnectionEditorModel(editing: saved, password: "p%40ss")
    #expect(editor.password == "p@ss" && editor.title == "Edit Connection")
    #expect(try #require(editor.makeProfile()).password == .keep)
    #expect(try #require(editor.makeProfile()).profile.agentLevel == .read)  // production caps agents (MCP-04)
    #expect(try #require(editor.makeProfile()).profile.id == saved.id)
    editor.password = "new"
    #expect(try #require(editor.makeProfile()).password == .set("new"))
    editor.password = ""
    #expect(try #require(editor.makeProfile()).password == .remove)
    editor.folder = "  "
    #expect(try #require(editor.makeProfile()).profile.folder == nil)
    #expect(ConnectionEditorModel(editing: ConnectionProfile(name: "x", uri: "bad"), password: nil).uriError != nil)
}

@Test("test connection runs through the connector and reports each step", .spec("CONN-05"))
func testConnection() async {
    let connector = InMemoryDatabaseConnector(failingHosts: ["down:1"])
    let editor = ConnectionEditorModel()
    editor.uriText = "mongodb://up:1"
    #expect(editor.testSucceeded == nil)
    await editor.runTest(using: connector)
    #expect(editor.testSteps.count == 1)
    #expect(editor.testSucceeded == true && !editor.isTesting)
    editor.uriText = "mongodb://down:1"
    await editor.runTest(using: connector)
    #expect(editor.testSucceeded == false)
    editor.uriText = "nope"
    await editor.runTest(using: connector)  // invalid: nothing runs
    #expect(editor.testSucceeded == false)
    editor.cancelTest()
    #expect(!editor.isTesting)
}

// QA F-M3-3: a test's results stayed on screen, green, after the settings it tested changed.
@Test("test results go out of date when what they tested changes; other fields don't", .spec("CONN-05"))
func outdatedTestResults() async {
    let connector = InMemoryDatabaseConnector()
    let editor = ConnectionEditorModel()
    editor.uriText = "mongodb://up:1"
    #expect(!editor.testResultsAreOutdated)  // nothing tested yet
    await editor.runTest(using: connector)
    #expect(editor.testSucceeded == true && !editor.testResultsAreOutdated)
    editor.name = "Up"
    editor.environment = .production
    #expect(!editor.testResultsAreOutdated)  // not what the test connected with
    editor.uriText = "mongodb://up:2"
    #expect(editor.testResultsAreOutdated)
    editor.uriText = "mongodb://up:1"
    #expect(!editor.testResultsAreOutdated)  // back to what was tested
    editor.usesSSH = true
    #expect(editor.testResultsAreOutdated)
    editor.usesSSH = false
    editor.uriText = "mongodb://up:3"
    await editor.runTest(using: connector)
    #expect(!editor.testResultsAreOutdated)  // a new test, of these settings
}

// QA F-M2-8: a typo such as retryWrite=true was accepted without a word, and connecting ignored it.
@Test("an option connecting would ignore is pointed out, with the option a typo meant", .spec("CONN-02"))
func ignoredOptions() {
    let editor = ConnectionEditorModel()
    editor.uriText = "mongodb://h/?retryWrites=true&appName=x&w=majority"
    #expect(editor.ignoredOptionsWarning == nil)
    editor.uriText = "mongodb://h/?retryWrite=true"
    #expect(
        editor.ignoredOptionsWarning
            == "Tallhorn doesn't recognize the option “retryWrite”: connecting ignores it. Did you mean “retryWrites”?")
    editor.extraOptionsText = "fooBarOption=1"
    #expect(
        editor.ignoredOptionsWarning == "Tallhorn doesn't recognize the option “fooBarOption”: connecting ignores it.")
    editor.extraOptionsText = "fooBarOption=1\nretryWrite=true"
    #expect(
        editor.ignoredOptionsWarning
            == "Tallhorn doesn't recognize these options: “fooBarOption” and “retryWrite”. Connecting ignores them.")
}

// QA 2026-11-16 B8: the warning stayed under a string that no longer had the option, or didn't parse at all.
@Test("the ignored-option warning goes away with the string it was about", .spec("CONN-02"))
func ignoredOptionsWarningIsNotStale() {
    let editor = ConnectionEditorModel()
    editor.uriText = "mongodb://h/?retryWrite=true"
    #expect(editor.ignoredOptionsWarning != nil)
    editor.uriText = "mongodb://a b"
    #expect(editor.validationMessage == "The host name “a b” contains a space.")
    #expect(editor.ignoredOptionsWarning == nil)
    editor.uriText = "mongodb://h"
    #expect(editor.validationMessage == nil && editor.ignoredOptionsWarning == nil)
}

// QA F-M3-2: an alias that needs a jump host was refused only at Test or Connect, and could be saved.
@Test("an SSH config alias that needs a jump host is flagged as it's typed, and can't be saved", .spec("CONN-16"))
func sshAliasNeedsProxy() {
    let editor = ConnectionEditorModel()
    editor.name = "Behind"
    editor.uriText = "mongodb://db.internal:27017"
    editor.usesSSH = true
    editor.setSSHFile(.config, path: "/Users/me/.ssh/config", bookmark: nil)
    editor.setSSHConfig(
        SSHConfigFile(
            parsing:
                "Host behind\n  HostName 10.0.0.5\n  ProxyJump gateway\nHost direct\n  HostName 10.0.0.6\n  User ann\n")
    )
    editor.ssh.host = "behind"
    #expect(editor.sshProblem?.hasPrefix("“behind” is reached through another server") == true)
    #expect(editor.saveProblem == editor.sshProblem && !editor.canTest)
    editor.ssh.host = "direct"
    #expect(editor.sshProblem == nil)
}

@Test("the editor knows whether anything changed since it opened", .spec("CONN-01"))
func editorChanges() {
    let editor = ConnectionEditorModel(
        editing: ConnectionProfile(name: "Local", uri: "mongodb://localhost:27017"), password: nil)
    #expect(!editor.hasChanges)
    editor.name = "Other"
    #expect(editor.hasChanges)
    editor.name = "Local"
    #expect(!editor.hasChanges)
    editor.isReadOnly = true
    #expect(editor.hasChanges)
    let blank = ConnectionEditorModel()
    #expect(!blank.hasChanges)
    blank.uriText = "mongodb://h"
    #expect(blank.hasChanges)
}

@Test("the test URI includes the password only when there's a user")
func testURIPassword() async {
    let connector = ScriptedDatabaseConnector()
    let editor = ConnectionEditorModel()
    editor.uriText = "mongodb://ann@h"
    editor.password = "a b"
    await editor.runTest(using: connector)
    #expect(connector.calls.connectedURIs.last == "mongodb://ann:a%20b@h")
}

@Test("workspace: edit, duplicate and update a saved connection", .spec("CONN-01", "CONN-08"))
func workspaceEditing() async throws {
    let keychain = InMemoryKeychainClient()
    let repository = try StoredConnectionRepository.inMemory(keychain: keychain)
    let connector = ScriptedDatabaseConnector()
    let profile = ConnectionProfile(name: "Local", uri: "mongodb://ann@localhost:27017")
    try repository.save(profile, password: .set("pw"))
    let model = WorkspaceModel(connections: [profile], connector: connector, repository: repository)
    await model.connect(profile.id)
    #expect(model.node(profile.id)?.state == .connected)

    model.beginEditing(profile.id)
    #expect(model.editor?.password == "pw")
    model.editor?.name = "Renamed"
    model.editor?.folder = "Work"
    #expect(await model.commitEditor())
    #expect(model.node(profile.id)?.profile.name == "Renamed")
    #expect(model.node(profile.id)?.state == .connected)  // nothing about connecting changed
    #expect(model.connectionGroups.map(\.folder) == ["Work"])
    #expect(model.folders == ["Work"])

    model.beginEditing(profile.id)
    model.editor?.edit { $0.appName = "Changed" }
    #expect(await model.commitEditor())
    #expect(model.node(profile.id)?.state == .disconnected)  // settings changed: reconnect with new ones
    #expect(try repository.loadAll().first?.uri == "mongodb://ann@localhost:27017/?appName=Changed")

    model.beginDuplicate(profile.id)
    #expect(model.editor?.name == "Renamed Copy" && model.editor?.password == "pw" && model.editor?.folder == "Work")
    #expect(await model.commitEditor())
    #expect(model.connections.count == 2)
    let copy = try #require(model.connections.last)
    #expect(try repository.password(for: copy.id) == "pw")

    model.beginEditing(UUID())  // unknown: nothing opens
    #expect(model.editor == nil)
}

@Test("memory-only workspaces keep edited passwords in the profile")
func memoryOnlyPasswords() async throws {
    let connector = ScriptedDatabaseConnector()
    let profile = ConnectionProfile(name: "M", uri: "mongodb://ann:old@h")
    let model = WorkspaceModel(connections: [profile], connector: connector)
    #expect(await model.update(ConnectionProfile(id: profile.id, name: "M", uri: "mongodb://ann@h")))
    #expect(model.node(profile.id)?.profile.uri == "mongodb://ann:old@h")
    #expect(
        await model.update(ConnectionProfile(id: profile.id, name: "M", uri: "mongodb://ann@h"), password: .set("n")))
    #expect(model.node(profile.id)?.profile.uri == "mongodb://ann:n@h")
    #expect(await model.update(ConnectionProfile(id: profile.id, name: "M", uri: "mongodb://ann@h"), password: .remove))
    #expect(model.node(profile.id)?.profile.uri == "mongodb://ann@h")
    #expect(!(await model.update(ConnectionProfile(name: "unknown", uri: "mongodb://x"))))
    #expect(model.add(ConnectionProfile(name: "N", uri: "mongodb://bob@h"), password: .set("s")))
    #expect(model.connections.last?.profile.uri == "mongodb://bob:s@h")
}

// MARK: - Secret options (CONN-06)

private let pemPassword = "pem-\(UUID().uuidString)"
private let sessionToken = "token-\(UUID().uuidString)"
private let secretURI =
    "mongodb://ann@h/?tls=true&tlsCertificateKeyFilePassword=\(pemPassword)"
    + "&authMechanismProperties=AWS_SESSION_TOKEN:\(sessionToken)&w=majority"

/// A workspace whose one saved connection has a password and two secret options in the Keychain.
private func savedWithSecrets(_ connector: ScriptedDatabaseConnector = ScriptedDatabaseConnector()) throws
    -> (WorkspaceModel, StoredConnectionRepository, InMemoryKeychainClient, UUID)
{
    let keychain = InMemoryKeychainClient()
    let repository = try StoredConnectionRepository.inMemory(keychain: keychain)
    let profile = ConnectionProfile(name: "Secrets", uri: secretURI)
    try repository.save(profile, password: .set("pw"))
    let model = WorkspaceModel(connections: try repository.loadAll(), connector: connector, repository: repository)
    return (model, repository, keychain, profile.id)
}

@Test("editing Other Options keeps masked secrets and unchanged values exactly as they were", .spec("CONN-02"))
func otherOptionsKeepRawValues() {
    let saved = ConnectionProfile(
        name: "x",
        uri: "mongodb://u@h/?tlsCertificateKeyFilePassword=********&authMechanismProperties=********&w=majority")
    let editor = ConnectionEditorModel(editing: saved, password: nil)
    #expect(
        editor.extraOptionsText
            == "tlsCertificateKeyFilePassword=********\nauthMechanismProperties=********\nw=majority")
    editor.extraOptionsText += "\nretryWrites=false"
    #expect(
        editor.uriText
            == "mongodb://u@h/?tlsCertificateKeyFilePassword=********&authMechanismProperties=********&w=majority"
            + "&retryWrites=false")
    editor.extraOptionsText = "w=1 x\nretryWrites=false"  // a changed value is encoded again
    #expect(editor.uriText == "mongodb://u@h/?w=1%20x&retryWrites=false")
}

@Test("an option repeated or unreadable in Other Options is explained, not saved", .spec("CONN-02"))
func otherOptionsRepeatRefused() {
    let editor = ConnectionEditorModel()
    editor.uriText = "mongodb://h/?tls=true"
    // libmongoc would use the later value, so the form would show TLS on for a plaintext connection.
    editor.extraOptionsText = "ssl=false"
    #expect(editor.validationMessage?.contains("more than once") == true)
    #expect(!editor.canSave && editor.makeProfile() == nil)
    editor.uriText = "mongodb://h/?tls=true"
    #expect(editor.isValid)
    editor.extraOptionsText = "tlsInsecure=maybe"
    #expect(editor.validationMessage?.contains("true or false") == true)
    editor.extraOptionsText = ""
    #expect(editor.isValid && editor.uriText == "mongodb://h/?tls=true")
}

@Test(
    "saving after editing Other Options keeps the stored certificate password and AWS session token",
    .spec("CONN-02", "CONN-06"))
func otherOptionsSavePathKeepsSecrets() async throws {
    let (model, repository, keychain, id) = try savedWithSecrets()
    func storedOptions() throws -> [String: String] {
        let json = try keychain.get(
            service: StoredConnectionRepository.keychainService, account: id.uuidString + "#options")
        return try JSONDecoder().decode([String: String].self, from: Data(try #require(json).utf8))
    }
    let before = try storedOptions()
    #expect(before.count == 2)
    model.beginEditing(id)
    let editor = try #require(model.editor)
    editor.extraOptionsText += "\nretryWrites=false"
    #expect(await model.commitEditor())

    let saved = try #require(try repository.loadAll().first)
    #expect(!saved.uri.contains(pemPassword) && !saved.uri.contains("%2A"))
    #expect(try storedOptions() == before)
    let resolved = try repository.resolvedURI(for: saved)
    #expect(resolved.contains("tlsCertificateKeyFilePassword=\(pemPassword)"))
    #expect(resolved.contains("authMechanismProperties=AWS_SESSION_TOKEN:\(sessionToken)"))
    #expect(resolved.hasSuffix("&retryWrites=false") && resolved.hasPrefix("mongodb://ann:pw@h/"))
}

@Test("Test Connection on a saved connection uses its saved secret options, not the mask", .spec("CONN-05", "CONN-06"))
func testConnectionResolvesSecrets() async throws {
    let connector = ScriptedDatabaseConnector()
    let (model, _, _, id) = try savedWithSecrets(connector)
    model.beginEditing(id)
    await model.testEditorConnection()
    #expect(model.editor?.testSucceeded == true)
    #expect(connector.calls.connectedURIs.last == secretURI.replacingOccurrences(of: "ann@", with: "ann:pw@"))
}

@Test("a duplicate keeps the original's secret options, in its own Keychain items", .spec("CONN-06"))
func duplicateCopiesSecrets() async throws {
    let connector = ScriptedDatabaseConnector()
    let (model, repository, _, id) = try savedWithSecrets(connector)
    model.beginDuplicate(id)
    await model.testEditorConnection()  // the copy tests with the original's secrets too
    #expect(connector.calls.connectedURIs.last == secretURI.replacingOccurrences(of: "ann@", with: "ann:pw@"))
    #expect(await model.commitEditor())
    let copy = try #require(model.connections.last?.profile)
    #expect(copy.id != id && !copy.uri.contains(pemPassword))
    #expect(
        try repository.resolvedURI(for: copy) == secretURI.replacingOccurrences(of: "ann@", with: "ann:pw@"))
    try repository.delete(id)  // the copy doesn't depend on the original's items
    #expect(
        try repository.resolvedURI(for: copy) == secretURI.replacingOccurrences(of: "ann@", with: "ann:pw@"))
}

@Test("secrets that can't be read stop Test Connection and Duplicate with a clear problem", .spec("CONN-06"))
func unreadableSecretsExplained() async throws {
    let profile = ConnectionProfile(name: "F", uri: "mongodb://h/?tlsCertificateKeyFilePassword=********")
    let connector = ScriptedDatabaseConnector()
    let model = WorkspaceModel(
        connections: [profile], connector: connector, repository: FailingConnectionRepository())
    model.beginDuplicate(profile.id)
    await model.testEditorConnection()
    #expect(model.editor?.testSucceeded == false && connector.calls.connect == 0)
    #expect(!(await model.commitEditor()))
    #expect(model.problem?.message == "The secrets saved for the connection being copied couldn't be read.")
    #expect(model.editor != nil && model.connections.count == 1)
}

// MARK: - Agents' databases (MCP-02)

@Test("a pasted database list with Windows line endings is split into names", .spec("MCP-02"))
func crlfDatabaseList() {
    let editor = ConnectionEditorModel()
    editor.agentLevel = .read
    editor.limitsAgentDatabases = true
    editor.agentDatabasesText = "sales\r\nanalytics\r\n\r\nlogs, sales\u{2028}archive"
    #expect(editor.agentDatabases == ["sales", "analytics", "logs", "archive"])
}

@Test("\"Only These\" with no names can't be saved while agents have access", .spec("MCP-02"))
func emptyDatabaseListRefused() throws {
    let editor = ConnectionEditorModel(uri: try MongoURI(parsing: "mongodb://h"))
    editor.agentLevel = .read
    editor.limitsAgentDatabases = true
    editor.agentDatabasesText = " \n , "
    #expect(editor.agentDatabasesProblem == "List the databases agents may use, or choose All Databases.")
    #expect(editor.saveProblem == editor.agentDatabasesProblem && !editor.canSave && editor.makeProfile() == nil)
    #expect(editor.isValid)  // Test Connection still works
    // Said under the connection string unless the Agents section, which says it next to the list, is open.
    #expect(editor.connectionStringMessage == editor.agentDatabasesProblem)
    editor.section = .agents
    #expect(editor.connectionStringMessage == nil)
    editor.uriText = "nope"
    #expect(
        editor.connectionStringMessage == editor.validationMessage && editor.saveProblem == editor.validationMessage)
    editor.uriText = "mongodb://h"
    editor.agentLevel = .blocked  // agents can't use the connection at all: nothing to lock them out of
    #expect(editor.agentDatabasesProblem == nil && editor.canSave)
    editor.agentLevel = .read
    editor.agentDatabasesText = "sales"
    #expect(editor.canSave && editor.makeProfile()?.profile.agentDatabases == ["sales"])
}

// MARK: - Saving (L21) and files (CONN-04)

@Test("a new connection keeps one id however many times saving is tried", .spec("CONN-01"))
func newConnectionKeepsItsID() throws {
    let editor = ConnectionEditorModel()
    let first = try #require(editor.makeProfile()).profile.id
    editor.name = "Renamed"
    #expect(try #require(editor.makeProfile()).profile.id == first)
    #expect(ConnectionEditorModel().makeProfile()?.profile.id != first)
}

@Test("a chosen file is named in the URI with its bookmark; one no longer named isn't saved", .spec("CONN-04"))
func chosenFilesAndBookmarks() async throws {
    let files = FakeConnectionFileAccess()
    let model = WorkspaceModel(connector: ScriptedDatabaseConnector(), fileAccess: files)
    model.beginNewConnection()
    let editor = try #require(model.editor)
    editor.uriText = "mongodb://h/?tls=true"
    await model.chooseEditorFile(.certificateAuthority, .success(URL(fileURLWithPath: "/certs/ca.pem")))
    await model.chooseEditorFile(.clientCertificate, .success(URL(fileURLWithPath: "/certs/me.pem")))
    await model.chooseEditorFile(.clientCertificate, .failure(CocoaError(.userCancelled)))  // nothing changes
    #expect(editor.uri.tlsCAFile == "/certs/ca.pem" && editor.uri.tlsCertificateKeyFile == "/certs/me.pem")
    #expect(files.calls.bookmarked == ["/certs/ca.pem", "/certs/me.pem"])
    #expect(
        try #require(editor.makeProfile()).profile.fileBookmarks == [
            "/certs/ca.pem": FakeConnectionFileAccess.bookmark("/certs/ca.pem"),
            "/certs/me.pem": FakeConnectionFileAccess.bookmark("/certs/me.pem"),
        ])
    editor.setFile(.clientCertificate, path: nil, bookmark: nil)
    editor.uriText = "mongodb://h/?tls=true&tlsCAFile=/typed/ca.pem"  // a typed path has no bookmark
    #expect(try #require(editor.makeProfile()).profile.fileBookmarks.isEmpty)

    files.failBookmarking(with: CocoaError(.fileReadNoPermission))
    await model.chooseEditorFile(.certificateAuthority, .success(URL(fileURLWithPath: "/certs/other.pem")))
    #expect(editor.uri.tlsCAFile == "/certs/other.pem" && editor.currentFileBookmarks.isEmpty)
}

@Test("Test Connection opens the files it names for the test, and explains one it can't open", .spec("CONN-04"))
func testConnectionOpensFiles() async throws {
    let files = FakeConnectionFileAccess()
    let connector = ScriptedDatabaseConnector()
    let saved = ConnectionProfile(
        name: "TLS", uri: "mongodb://h/?tls=true&tlsCAFile=%2Fold%2Fca.pem",
        fileBookmarks: ["/old/ca.pem": FakeConnectionFileAccess.bookmark("/old/ca.pem")])
    let model = WorkspaceModel(connections: [saved], connector: connector, fileAccess: files)
    model.beginEditing(saved.id)
    files.move("/old/ca.pem", to: "/new/ca.pem")
    await model.testEditorConnection()
    #expect(connector.calls.connectedURIs.last == "mongodb://h/?tls=true&tlsCAFile=%2Fnew%2Fca.pem")
    #expect(files.calls.opened.count == 1 && files.calls.held == 0)

    files.failOpening(with: Problem(title: "Can't find the CA file “ca.pem”", message: "It was moved or deleted."))
    await model.testEditorConnection()
    let step = try #require(model.editor?.testSteps.first)
    #expect(step.kind == .connect && step.isFailure && connector.calls.connect == 1)
}

@Test("save and password-read failures become problems")
func editorFailures() async {
    let profile = ConnectionProfile(name: "F", uri: "mongodb://h")
    let model = WorkspaceModel(
        connections: [profile], connector: ScriptedDatabaseConnector(), repository: FailingConnectionRepository())
    model.beginEditing(profile.id)
    #expect(model.problem?.title == "Couldn't read the saved password")
    model.problem = nil
    #expect(!(await model.commitEditor()))
    #expect(model.problem?.title == "Couldn't save “F”")
    #expect(model.editor != nil)  // stays open so nothing is lost
    await model.testEditorConnection()
    #expect(model.editor?.testSucceeded == true)
}
