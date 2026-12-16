import BisonDomain
import BisonFeatures
import BisonTestSupport
import Foundation
import SuiteCore
import SuiteKeychain
import SuiteTestSupport
import Synchronization
import Testing

/// Records the profile each connection opens with, then connects through the scripted fake.
private nonisolated final class RecordingConnector: DatabaseConnector {
    let base = ScriptedDatabaseConnector()
    private let profiles = Mutex<[ConnectionProfile]>([])

    var connected: [ConnectionProfile] { profiles.withLock { $0 } }

    func connect(to profile: ConnectionProfile) async throws -> any DatabaseClient {
        profiles.withLock { $0.append(profile) }
        return try await base.connect(to: profile)
    }
}

private let target = SSHForwarding.Target(host: "db.internal", port: 27017)
private let bastion = SSHSettings(host: "bastion.example.com", username: "deploy", authentication: .password)
private let bastionKey = FakeSSHTunnelOpener.key(host: "bastion.example.com", port: 22)

private func trusted(_ settings: SSHSettings = bastion) -> SSHSettings {
    var settings = settings
    settings.trustedHostKey = bastionKey
    return settings
}

private struct Harness {
    let model: WorkspaceModel
    let repository: StoredConnectionRepository
    let keychain: InMemoryKeychainClient
    let tunnels: FakeSSHTunnelOpener
    let files: FakeConnectionFileAccess
    let connector: RecordingConnector
    let id: UUID

    var node: ConnectionNode? { model.node(id) }
    var session: FakeSSHTunnelSession? { tunnels.sessions.last }
    var prompt: HostKeyPrompt? { model.hostKeyPrompt(on: .mainWindow) }
}

private func harness(
    ssh: SSHSettings? = trusted(), secrets: SSHSecretChanges = SSHSecretChanges(password: .set("pw")),
    fileBookmarks: [String: Data] = [:]
) throws -> Harness {
    let keychain = InMemoryKeychainClient()
    let repository = try StoredConnectionRepository.inMemory(keychain: keychain)
    let profile = ConnectionProfile(
        name: "Behind SSH", uri: "mongodb://db.internal:27017", fileBookmarks: fileBookmarks, ssh: ssh)
    try repository.save(profile, password: .keep, ssh: secrets)
    let tunnels = FakeSSHTunnelOpener()
    let files = FakeConnectionFileAccess()
    let connector = RecordingConnector()
    let model = WorkspaceModel(
        connections: try repository.loadAll(), connector: connector, repository: repository, fileAccess: files,
        tunnels: tunnels)
    return Harness(
        model: model, repository: repository, keychain: keychain, tunnels: tunnels, files: files, connector: connector,
        id: profile.id)
}

// MARK: Connecting

@Test(
    "connecting through SSH opens the tunnel first, then MongoDB at its local port", .spec("CONN-16"),
    .timeLimit(.minutes(3)))
func connectsThroughTheTunnel() async throws {
    let h = try harness()
    await h.model.connect(h.id)
    #expect(h.node?.state == .connected)
    #expect(h.tunnels.requests == [.init(settings: trusted(), secret: "pw", target: target)])
    let session = try #require(h.session)
    let opened = try #require(h.connector.connected.first)
    #expect(opened.ssh?.forwardedPort == session.localPort)
    #expect(opened.uri == "mongodb://db.internal:27017")  // the connector points it at the tunnel
    try await waitUntil { h.node?.tunnel == .up }
    #expect(h.model.connections.first?.profile.ssh?.forwardedPort == nil)  // never kept, never saved
}

@Test("disconnecting closes the client before the tunnel frees its port", .spec("CONN-16"), .timeLimit(.minutes(3)))
func disconnectOrder() async throws {
    let h = try harness()
    await h.model.connect(h.id)
    let session = try #require(h.session)
    let closesWhenStopped = Mutex<Int?>(nil)
    let base = h.connector.base
    session.whenStopped { closesWhenStopped.withLock { $0 = base.calls.close } }
    await h.model.disconnect(h.id)
    #expect(session.isStopped && closesWhenStopped.withLock { $0 } == 1)
    #expect(h.files.calls.released == 1 && h.files.calls.held == 0)
    #expect(h.node?.state == .disconnected && h.node?.tunnel == nil)
}

@Test(
    "a cancelled disconnect still waits for the tunnel to stop before the files go; every stop waits for the one",
    .spec("CONN-16"), .timeLimit(.minutes(3)))
func stopWaitsEvenWhenCancelled() async throws {
    let h = try harness()
    await h.model.connect(h.id)
    let session = try #require(h.session)
    session.holdStop()
    let disconnecting = Task { await h.model.disconnect(h.id) }
    disconnecting.cancel()
    await session.waitUntilStopIsHeld()
    // Another caller (a cancelled one too) waits for the same stop.
    let other = Task { () -> Bool in
        await session.stop()
        return session.isStopped
    }
    other.cancel()
    #expect(h.files.calls.held == 1 && !session.isStopped)  // the port's still taken: the files stay open
    session.releaseStop()
    await disconnecting.value
    #expect(await other.value)  // it returned only once the tunnel had stopped
    #expect(session.isStopped && h.files.calls.held == 0 && session.stops == 2)
}

@Test(
    "a dropped tunnel shows it's reconnecting; one that gives up fails the connection and closes it",
    .spec("CONN-16"), .timeLimit(.minutes(3)))
func tunnelStatusFollowsTheConnection() async throws {
    let h = try harness()
    await h.model.connect(h.id)
    let session = try #require(h.session)
    let lost = Problem(title: "SSH connection lost", message: "The tunnel to the SSH server stopped working.")
    session.set(.reconnecting(attempt: 1, problem: lost))
    try await waitUntil { h.node?.tunnel == .reconnecting(attempt: 1, problem: lost) }
    #expect(h.node?.state == .connected)  // the client stays; it reconnects through the restarted tunnel
    session.set(.up)
    try await waitUntil { h.node?.tunnel == .up }

    session.set(.failed(lost))
    try await waitUntil { h.node?.state == .failed(lost) }
    // It closes behind the failed state: the client, then the tunnel, then the files.
    await h.files.waitUntilReleased(1)
    #expect(h.connector.base.calls.close == 1 && session.isStopped)
    #expect(h.files.calls.held == 0 && h.node?.databases.isEmpty == true)
    #expect(h.model.client(for: h.id) == nil)
    // It gave up at the SSH tunnel: agents hear only that (MCP-36).
    #expect(h.node?.sshFailure == .failed)
}

@Test(
    "a tunnel that can't open fails the connection: nothing connects directly", .spec("CONN-16"),
    .timeLimit(.minutes(3)))
func tunnelFailureStopsTheConnection() async throws {
    let h = try harness()
    let refused = Problem(title: "SSH sign-in as deploy failed", message: "The server rejected the password or key.")
    h.tunnels.fail(at: .sshSignIn, with: refused)
    await h.model.connect(h.id)
    #expect(h.node?.state == .failed(refused))
    #expect(h.node?.sshFailure == .failed)
    #expect(h.connector.connected.isEmpty && h.files.calls.held == 0)
}

@Test(
    "where SSH tunnels aren't available, an SSH connection explains why", .spec("CONN-16"), .timeLimit(.minutes(3)))
func unavailableTunnels() async throws {
    let profile = ConnectionProfile(name: "x", uri: "mongodb://db", ssh: bastion)
    let model = WorkspaceModel(
        connections: [profile], connector: ScriptedDatabaseConnector(), fileAccess: FakeConnectionFileAccess())
    await model.connect(profile.id)
    guard case .failed(let problem)? = model.node(profile.id)?.state else {
        Issue.record("expected a failure")
        return
    }
    #expect(problem.title == "SSH tunnels aren't available here")
    #expect(model.node(profile.id)?.sshFailure == .failed)
}

@Test(
    "the tunnel signs in with the Keychain's secret and reads the key file through its grant", .spec("CONN-16"),
    .timeLimit(.minutes(3)))
func keyFileAndSecret() async throws {
    var settings = trusted()
    settings.authentication = .privateKey
    settings.keyFilePath = "/Users/me/.ssh/id_work"
    let h = try harness(
        ssh: settings, secrets: SSHSecretChanges(passphrase: .set("phrase")),
        fileBookmarks: ["/Users/me/.ssh/id_work": FakeConnectionFileAccess.bookmark("/Users/me/.ssh/id_work")])
    h.files.move("/Users/me/.ssh/id_work", to: "/Users/me/keys/id_work")
    await h.model.connect(h.id)
    #expect(h.files.calls.openedSSHFiles == [["/Users/me/.ssh/id_work"]])
    let request = try #require(h.tunnels.requests.first)
    #expect(request.secret == "phrase")
    #expect(request.settings.keyFilePath == "/Users/me/keys/id_work")  // followed where it moved
    // …and the connection remembers the new place.
    #expect(try h.repository.loadAll().first?.ssh?.keyFilePath == "/Users/me/keys/id_work")
    #expect(h.files.calls.held == 1)  // held while connected: a restart reads the key again
}

// MARK: Host keys

@Test(
    "a host key no one trusted is asked about; trusting it saves it with the connection", .spec("CONN-16"),
    .timeLimit(.minutes(3)))
func trustOnFirstUse() async throws {
    let h = try harness(ssh: bastion)
    let attempt = Task { await h.model.connect(h.id) }
    try await waitUntil { h.prompt != nil }
    let prompt = try #require(h.prompt)
    #expect(prompt.connection == "Behind SSH" && prompt.key == bastionKey && prompt.surface == .mainWindow)
    #expect(prompt.previous == nil)
    #expect(h.connector.connected.isEmpty)  // nothing goes on until the user answers
    h.model.answerHostKey(prompt.id, trust: true)
    await attempt.value
    #expect(h.node?.state == .connected && h.prompt == nil)
    #expect(h.node?.profile.ssh?.trustedHostKey == bastionKey)
    #expect(try h.repository.loadAll().first?.ssh?.trustedHostKey == bastionKey)
    #expect(try h.repository.sshSecrets(for: h.id).password == "pw")  // saving the key kept the secret

    // From now on the key is checked, not asked about.
    await h.model.disconnect(h.id)
    await h.model.connect(h.id)
    #expect(h.node?.state == .connected && h.model.hostKeyPrompts.isEmpty)
}

@Test("declining a host key fails the connection and trusts nothing", .spec("CONN-16"), .timeLimit(.minutes(3)))
func declinedHostKey() async throws {
    let h = try harness(ssh: bastion)
    let attempt = Task { await h.model.connect(h.id) }
    try await waitUntil { h.prompt != nil }
    h.model.answerHostKey(try #require(h.prompt).id, trust: false)
    await attempt.value
    guard case .failed(let problem)? = h.node?.state else {
        Issue.record("expected a failure")
        return
    }
    #expect(problem.title == "SSH host key not trusted")
    #expect(try h.repository.loadAll().first?.ssh?.trustedHostKey == nil && h.connector.connected.isEmpty)
}

@Test(
    "disconnecting while a host key is asked about withdraws the question", .spec("CONN-16"), .timeLimit(.minutes(3)))
func disconnectWithdrawsTheQuestion() async throws {
    let h = try harness(ssh: bastion)
    let attempt = Task { await h.model.connect(h.id) }
    try await waitUntil { h.prompt != nil }
    await h.model.disconnect(h.id)
    await attempt.value
    try await waitUntil { h.model.hostKeyPrompts.isEmpty }
    #expect(h.node?.state == .disconnected && h.connector.connected.isEmpty)
    #expect(try h.repository.loadAll().first?.ssh?.trustedHostKey == nil)
}

@Test(
    "a changed host key fails closed; forgetting the old one in the editor asks again", .spec("CONN-16"),
    .timeLimit(.minutes(3)))
func changedHostKey() async throws {
    let h = try harness()
    let changed = SSHHostKeyRecord(
        host: "bastion.example.com", port: 22, algorithm: "ssh-ed25519", fingerprint: "SHA256:changedChangedChanged")
    h.tunnels.presentKey(changed)
    await h.model.connect(h.id)
    guard case .failed(let problem)? = h.node?.state else {
        Issue.record("expected a failure")
        return
    }
    #expect(problem.title == "SSH host key has changed" && h.model.hostKeyPrompts.isEmpty)

    h.model.beginEditing(h.id)
    try #require(h.model.editor).forgetHostKey()
    #expect(await h.model.commitEditor())
    let attempt = Task { await h.model.connect(h.id) }
    try await waitUntil { h.prompt != nil }
    #expect(h.prompt?.key == changed)
    h.model.answerHostKey(try #require(h.prompt).id, trust: true)
    await attempt.value
    #expect(try h.repository.loadAll().first?.ssh?.trustedHostKey == changed)
}

// MARK: Editing

@Test(
    "changing the tunnel reconnects; deleting the connection stops it and forgets its secrets", .spec("CONN-16"),
    .timeLimit(.minutes(3)))
func editAndDelete() async throws {
    let h = try harness()
    await h.model.connect(h.id)
    let first = try #require(h.session)

    h.model.beginEditing(h.id)
    let editor = try #require(h.model.editor)
    #expect(editor.usesSSH && editor.sshPassword == "pw")
    editor.name = "Renamed"
    #expect(await h.model.commitEditor())
    #expect(h.node?.state == .connected && !first.isStopped)  // a new name changes nothing about the way in

    h.model.beginEditing(h.id)
    try #require(h.model.editor).ssh.host = "other.example.com"
    #expect(await h.model.commitEditor())
    #expect(first.isStopped && h.node?.state == .disconnected)
    #expect(try h.repository.loadAll().first?.ssh?.host == "other.example.com")

    // Another server: its key is asked about, whatever was trusted for the old one, and the question says so.
    let attempt = Task { await h.model.connect(h.id) }
    try await waitUntil { h.prompt != nil }
    #expect(h.prompt?.key.host == "other.example.com" && h.prompt?.previous == bastionKey)
    h.model.answerHostKey(try #require(h.prompt).id, trust: true)
    await attempt.value
    let second = try #require(h.session)
    #expect(second !== first)
    await h.model.confirmDelete(h.id)
    #expect(second.isStopped && h.model.connections.isEmpty)
    #expect(h.keychain.count == 0)
}

@Test(
    "a host key trusted while the editor was open stays trusted when it's saved", .spec("CONN-16"),
    .timeLimit(.minutes(3)))
func keyTrustedDuringEditing() async throws {
    let h = try harness(ssh: bastion)
    h.model.beginEditing(h.id)
    let attempt = Task { await h.model.connect(h.id) }
    try await waitUntil { h.prompt != nil }
    h.model.answerHostKey(try #require(h.prompt).id, trust: true)
    await attempt.value
    try #require(h.model.editor).folder = "Work"
    #expect(await h.model.commitEditor())
    #expect(try h.repository.loadAll().first?.ssh?.trustedHostKey == bastionKey)
    #expect(h.node?.state == .connected)  // the tunnel didn't change
}

@Test(
    "Duplicate copies the tunnel and its secrets into the copy's own Keychain items", .spec("CONN-16", "CONN-06"),
    .timeLimit(.minutes(3)))
func duplicateCopiesTheTunnel() async throws {
    let h = try harness()
    h.model.beginDuplicate(h.id)
    let editor = try #require(h.model.editor)
    #expect(editor.usesSSH && editor.ssh == trusted() && editor.sshPassword == "pw")
    #expect(await h.model.commitEditor())
    let copy = try #require(h.model.connections.last)
    #expect(copy.id != h.id && copy.profile.ssh == trusted())
    #expect(try h.repository.sshSecrets(for: copy.id).password == "pw")
    await h.model.confirmDelete(h.id)
    #expect(try h.repository.sshSecrets(for: copy.id).password == "pw")  // the copy's are its own
}

@Test("choosing the SSH key and config files keeps bookmarks for them", .spec("CONN-16"), .timeLimit(.minutes(3)))
func chooseSSHFiles() async throws {
    let files = FakeConnectionFileAccess()
    let model = WorkspaceModel(connector: ScriptedDatabaseConnector(), fileAccess: files)
    model.beginNewConnection()
    let editor = try #require(model.editor)
    editor.usesSSH = true
    await model.chooseEditorSSHFile(.privateKey, .success(URL(fileURLWithPath: "/Users/me/.ssh/id_work")))
    await model.chooseEditorSSHFile(.config, .success(URL(fileURLWithPath: "/Users/me/.ssh/config")))
    await model.chooseEditorSSHFile(.config, .failure(CocoaError(.userCancelled)))  // nothing changes
    #expect(editor.ssh.keyFilePath == "/Users/me/.ssh/id_work" && editor.ssh.configFilePath == "/Users/me/.ssh/config")
    #expect(editor.currentFileBookmarks.keys.sorted() == ["/Users/me/.ssh/config", "/Users/me/.ssh/id_work"])
    files.failBookmarking(with: FakeError())
    await model.chooseEditorSSHFile(.privateKey, .success(URL(fileURLWithPath: "/Users/me/other")))
    #expect(editor.ssh.keyFilePath == "/Users/me/other" && editor.currentFileBookmarks["/Users/me/other"] == nil)
}

@Test(
    "a chosen SSH config file is read for the editor's notes, and again when the connection is edited",
    .spec("CONN-16"), .timeLimit(.minutes(3)))
func sshConfigIsReadForTheNotes() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "bison-ssh-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let config = folder.appending(path: "config")
    try Data("Include conf.d/*\nHost work\n  HostName work.internal\n".utf8).write(to: config)

    let h = try harness()
    h.model.beginNewConnection()
    let editor = try #require(h.model.editor)
    editor.usesSSH = true
    editor.ssh.host = "workk"
    await h.model.chooseEditorSSHFile(.config, .success(config))
    #expect(
        editor.sshConfigNotes == [
            "Tallhorn doesn't follow Include lines in this file.",
            "“workk” isn't a Host in this file, so Tallhorn connects to it as a host name.",
        ])

    // A saved connection's config file is read through its bookmark when the editor opens.
    var saved = try #require(h.node?.profile)
    saved.ssh?.configFilePath = config.path
    saved.fileBookmarks = [config.path: FakeConnectionFileAccess.bookmark(config.path)]
    #expect(await h.model.update(saved))
    h.model.beginEditing(h.id)
    let editing = try #require(h.model.editor)
    try await waitUntil { editing.sshConfig != nil }
    #expect(editing.sshConfigNotes.first == "Tallhorn doesn't follow Include lines in this file.")
    #expect(h.files.calls.held == 0)  // the access ends once it's read

    // A file that can't be read has no notes (connecting explains it).
    await h.model.chooseEditorSSHFile(.config, .success(folder.appending(path: "missing")))
    #expect(editing.sshConfig == nil && editing.sshConfigNotes.isEmpty)
}

@Test(
    "a workspace that saves nothing keeps SSH secrets in memory for its tunnels", .spec("CONN-16"),
    .timeLimit(.minutes(3)))
func unsavedSecrets() async throws {
    let tunnels = FakeSSHTunnelOpener()
    let model = WorkspaceModel(
        connector: ScriptedDatabaseConnector(), fileAccess: FakeConnectionFileAccess(), tunnels: tunnels)
    let profile = ConnectionProfile(name: "x", uri: "mongodb://db.internal", ssh: trusted())
    #expect(model.add(profile, ssh: SSHSecretChanges(password: .set("pw"))))
    await model.connect(profile.id)
    #expect(tunnels.requests.map(\.secret) == ["pw"])
    model.beginEditing(profile.id)
    #expect(model.editor?.sshPassword == "pw")
    model.cancelEditor()
    var changed = profile
    changed.ssh?.username = "other"
    #expect(await model.update(changed, ssh: SSHSecretChanges(password: .remove)))
    await model.connect(profile.id)
    #expect(tunnels.requests.map(\.secret) == ["pw", nil])
}

// MARK: Test Connection

@Test(
    "Test Connection shows the SSH steps first, then MongoDB's, and stops the tunnel afterwards",
    .spec("CONN-16", "CONN-05"), .timeLimit(.minutes(3)))
func testConnectionThroughSSH() async throws {
    let tunnels = FakeSSHTunnelOpener()
    let files = FakeConnectionFileAccess()
    let model = WorkspaceModel(connector: ScriptedDatabaseConnector(), fileAccess: files, tunnels: tunnels)
    model.beginNewConnection()
    let editor = try #require(model.editor)
    editor.uriText = "mongodb://db.internal"
    editor.usesSSH = true
    editor.ssh = trusted()
    editor.sshPassword = "typed"
    await model.testEditorConnection()
    #expect(editor.testSteps.map(\.kind) == [.sshServer, .sshHostKey, .sshSignIn, .sshTunnel, .connect])
    #expect(editor.testSucceeded == true)
    #expect(tunnels.requests.map(\.secret) == ["typed"])
    // The test returns only once it's all over: the tunnel stopped, then the files released.
    let session = try #require(tunnels.sessions.first)
    #expect(session.isStopped && files.calls.held == 0)
}

@Test("a failed SSH step ends Test Connection there", .spec("CONN-16", "CONN-05"), .timeLimit(.minutes(3)))
func testConnectionStopsAtSSH() async throws {
    let tunnels = FakeSSHTunnelOpener()
    let connector = RecordingConnector()
    let files = FakeConnectionFileAccess()
    let model = WorkspaceModel(connector: connector, fileAccess: files, tunnels: tunnels)
    model.beginNewConnection()
    let editor = try #require(model.editor)
    editor.uriText = "mongodb://db.internal"
    editor.usesSSH = true
    editor.ssh = trusted()
    let refused = Problem(title: "SSH sign-in as deploy failed", message: "The server rejected the password or key.")
    tunnels.fail(at: .sshSignIn, with: refused)
    await model.testEditorConnection()
    #expect(editor.testSteps.first { $0.kind == .sshSignIn }?.status == .failed(refused))
    #expect(editor.testSteps.first { $0.kind == .connect }?.status == .skipped("Not reached"))
    #expect(editor.testSucceeded == false && connector.connected.isEmpty && files.calls.held == 0)
}

@Test(
    "a host key first seen in Test Connection is asked about over the editor and kept by it", .spec("CONN-16"),
    .timeLimit(.minutes(3)))
func testConnectionTrustsOverTheEditor() async throws {
    let tunnels = FakeSSHTunnelOpener()
    let model = WorkspaceModel(
        connector: ScriptedDatabaseConnector(), fileAccess: FakeConnectionFileAccess(), tunnels: tunnels)
    model.beginNewConnection()
    let editor = try #require(model.editor)
    editor.uriText = "mongodb://db.internal"
    editor.usesSSH = true
    editor.ssh = bastion
    let surface = HostKeyPrompt.Surface.sheet(editor.id)
    let test = Task { await model.testEditorConnection() }
    try await waitUntil { model.hostKeyPrompt(on: surface) != nil }
    let prompt = try #require(model.hostKeyPrompt(on: surface))
    #expect(prompt.connection == "db.internal" && model.hostKeyPrompt(on: .mainWindow) == nil)
    model.answerHostKey(prompt.id, trust: true)
    await test.value
    #expect(editor.ssh.trustedHostKey == bastionKey && editor.testSucceeded == true)

    // Closing the editor while it asks withdraws the question.
    editor.forgetHostKey()
    let again = Task { await model.testEditorConnection() }
    try await waitUntil { model.hostKeyPrompt(on: surface) != nil }
    model.cancelEditor()
    await again.value
    try await waitUntil { model.hostKeyPrompts.isEmpty }
}

@Test("a connection string a tunnel can't carry is refused at the SSH step", .spec("CONN-16"), .timeLimit(.minutes(3)))
func testConnectionRefusesSRVThroughSSH() async throws {
    let model = WorkspaceModel(
        connector: ScriptedDatabaseConnector(), fileAccess: FakeConnectionFileAccess(),
        tunnels: FakeSSHTunnelOpener())
    // The editor won't test this; a saved connection that somehow has it still fails clearly.
    let profile = ConnectionProfile(name: "x", uri: "mongodb+srv://cluster0.example.net", ssh: trusted())
    let connect = WorkspaceModel(
        connections: [profile], connector: ScriptedDatabaseConnector(), fileAccess: FakeConnectionFileAccess(),
        tunnels: FakeSSHTunnelOpener())
    await connect.connect(profile.id)
    guard case .failed(let problem)? = connect.node(profile.id)?.state else {
        Issue.record("expected a failure")
        return
    }
    #expect(problem.title.contains("mongodb+srv"))
    model.beginNewConnection()
    let editor = try #require(model.editor)
    editor.uriText = profile.uri
    editor.usesSSH = true
    editor.ssh = trusted()
    #expect(!editor.canTest)
    await model.testEditorConnection()
    #expect(editor.testSteps.isEmpty)
}
