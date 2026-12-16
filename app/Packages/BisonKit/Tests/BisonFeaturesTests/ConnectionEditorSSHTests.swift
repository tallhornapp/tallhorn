import BisonDomain
import BisonFeatures
import BisonTestSupport
import Foundation
import SuiteCore
import SuiteSSH
import SuiteTestSupport
import Testing

private let trusted = SSHHostKeyRecord(
    host: "bastion.example.com", port: 22, algorithm: "ssh-ed25519", fingerprint: "SHA256:abc")

/// An editor with SSH on, a host and a user: ready to save.
private func sshEditor(_ uri: String = "mongodb://db.internal:27017") -> ConnectionEditorModel {
    let editor = ConnectionEditorModel()
    editor.uriText = uri
    editor.usesSSH = true
    editor.ssh.host = " bastion.example.com "
    editor.ssh.username = "deploy "
    return editor
}

@Test("a new connection has no tunnel until SSH is turned on", .spec("CONN-16"), .timeLimit(.minutes(3)))
func noTunnelByDefault() throws {
    let editor = ConnectionEditorModel()
    editor.uriText = "mongodb://h"
    #expect(!editor.usesSSH && editor.sshProblem == nil && editor.sshNote == nil)
    #expect(try #require(editor.makeProfile()).profile.ssh == nil)
    #expect(editor.sshSecretChanges == .keep && editor.testProfile.ssh == nil)
    #expect(ConnectionEditorModel.Section.allCases.contains(.ssh))
}

@Test(
    "turning SSH on saves the tunnel, trimmed, and its password for the Keychain", .spec("CONN-16", "CONN-06"),
    .timeLimit(.minutes(3)))
func tunnelIsSaved() throws {
    let editor = sshEditor()
    editor.sshPassword = "s3cret"
    let made = try #require(editor.makeProfile())
    #expect(made.profile.ssh == SSHSettings(host: "bastion.example.com", username: "deploy"))
    #expect(editor.sshSecretChanges == SSHSecretChanges(password: .set("s3cret")))
    #expect(editor.testProfile.ssh == made.profile.ssh)
    #expect(editor.testSSHSecret == "s3cret")
    // Off again: nothing of the tunnel is saved, but the form remembers it.
    editor.usesSSH = false
    #expect(try #require(editor.makeProfile()).profile.ssh == nil)
    #expect(editor.ssh.host == " bastion.example.com ")
}

@Test(
    "what the tunnel still needs is said, and keeps it from being saved or tested", .spec("CONN-16"),
    .timeLimit(.minutes(3)))
func tunnelValidation() {
    let editor = sshEditor()
    editor.ssh.host = " "
    #expect(editor.sshProblem == "Enter the SSH server's host name.")
    #expect(!editor.canSave && !editor.canTest && editor.isValid)
    #expect(editor.connectionStringMessage == editor.sshProblem)
    editor.section = .ssh  // said in the SSH section, not twice
    #expect(editor.connectionStringMessage == nil)
    editor.ssh.host = "bastion"
    editor.sshPortText = "99999"
    #expect(editor.sshProblem == "The SSH port must be between 1 and 65535.")
    editor.sshPortText = "2222x"
    #expect(editor.ssh.port == 2222 && editor.sshPortText == "2222")
    editor.sshPortText = ""
    #expect(editor.ssh.port == nil)
    editor.ssh.username = ""
    #expect(editor.sshProblem == "Enter the SSH user name.")
    editor.setSSHFile(.config, path: "/Users/me/.ssh/config", bookmark: nil)
    #expect(editor.sshProblem == nil)  // the config file's User fills it in
    editor.ssh.authentication = .privateKey
    #expect(editor.sshProblem == "Choose the private key file.")
    editor.setSSHFile(.privateKey, path: "/Users/me/.ssh/id_work", bookmark: nil)
    #expect(editor.sshProblem == nil && editor.canSave && editor.canTest)
}

@Test(
    "a DNS seed list can't go through SSH; several hosts are explained before connecting", .spec("CONN-16"),
    .timeLimit(.minutes(3)))
func tunnelNotesAndRefusals() {
    let srv = sshEditor("mongodb+srv://cluster0.example.net")
    #expect(srv.sshProblem == "A DNS seed list (mongodb+srv) can't go through an SSH tunnel")
    #expect(srv.sshNote?.contains("Turn off DNS seed list") == true && !srv.canSave)
    let replicaSet = sshEditor("mongodb://a.internal:27017,b.internal:27017/?replicaSet=rs0")
    #expect(replicaSet.sshProblem == nil)
    #expect(replicaSet.sshNote?.contains("a.internal:27017") == true)
    #expect(sshEditor().sshNote == nil)
}

@Test(
    "TLS through the tunnel is flagged, and allowing other host names is the user's choice", .spec("CONN-16"),
    .timeLimit(.minutes(3)))
func tlsThroughTheTunnel() {
    let editor = sshEditor("mongodb://db.internal/?tls=true")
    #expect(editor.sshTLSChecksTunnelAddress)
    #expect(!editor.uri.tlsAllowInvalidHostnames)  // never turned on for them
    editor.allowInvalidHostNames()
    #expect(!editor.sshTLSChecksTunnelAddress && editor.uri.tlsAllowInvalidHostnames)
    #expect(editor.uriText.contains("tlsAllowInvalidHostnames=true"))
    editor.usesSSH = false
    editor.uriText = "mongodb://db.internal/?tls=true"
    #expect(!editor.sshTLSChecksTunnelAddress)
}

@Test("editing keeps, replaces or removes the saved SSH secrets", .spec("CONN-16", "CONN-06"), .timeLimit(.minutes(3)))
func editingSSHSecrets() throws {
    var settings = SSHSettings(host: "bastion.example.com", username: "deploy", trustedHostKey: trusted)
    let saved = ConnectionProfile(name: "x", uri: "mongodb://db", ssh: settings)
    let editor = ConnectionEditorModel(
        editing: saved, password: nil, sshSecrets: SSHSecrets(password: "pw", passphrase: "pp"))
    #expect(editor.usesSSH && editor.sshPassword == "pw" && editor.sshPassphrase == "pp")
    #expect(editor.trustedHostKeyWhenOpened == trusted)
    #expect(editor.sshSecretChanges == .keep)
    #expect(try #require(editor.makeProfile()).profile.ssh == settings)
    editor.sshPassword = ""
    editor.sshPassphrase = "new"
    #expect(editor.sshSecretChanges == SSHSecretChanges(password: .remove, passphrase: .set("new")))
    editor.ssh.authentication = .privateKey
    #expect(editor.testSSHSecret == "new")
    editor.sshPassphrase = ""
    #expect(editor.testSSHSecret == nil)

    // Forgetting the trusted key is the deliberate way to accept a changed one.
    editor.ssh.authentication = .password
    editor.forgetHostKey()
    settings.trustedHostKey = nil
    #expect(try #require(editor.makeProfile()).profile.ssh == settings)
    editor.trustHostKey(trusted)
    #expect(editor.ssh.trustedHostKey == trusted)
}

@Test("the SSH key and config files are kept with bookmarks while SSH is on", .spec("CONN-16"), .timeLimit(.minutes(3)))
func sshFileBookmarks() throws {
    let editor = sshEditor()
    editor.ssh.authentication = .privateKey
    editor.setSSHFile(.privateKey, path: "/k/id", bookmark: Data([1]))
    editor.setSSHFile(.config, path: "/k/config", bookmark: Data([2]))
    #expect(editor.currentFileBookmarks == ["/k/id": Data([1]), "/k/config": Data([2])])
    #expect(try #require(editor.makeProfile()).profile.fileBookmarks.count == 2)
    editor.setSSHFile(.config, path: nil, bookmark: nil)
    #expect(editor.currentFileBookmarks == ["/k/id": Data([1])])
    editor.usesSSH = false
    #expect(editor.currentFileBookmarks.isEmpty)
}

@Test("SSH file panels open in .ssh of the user's own home folder", .spec("CONN-16"), .timeLimit(.minutes(3)))
func sshFolderIsInTheRealHome() throws {
    let folder = try #require(ConnectionEditorModel.sshFolder)
    #expect(folder.lastPathComponent == ".ssh")
    // Tests aren't sandboxed, so the real home and NSHomeDirectory() agree here (in the app they don't).
    #expect(folder.deletingLastPathComponent().path == NSHomeDirectory())
    #expect(folder.deletingLastPathComponent().path == UserHomeDirectory.path)
}

@Test(
    "the SSH section says what in the config file Tallhorn doesn't follow, and when the server isn't one of its Hosts",
    .spec("CONN-16"), .timeLimit(.minutes(3)))
func sshConfigNotes() throws {
    let editor = sshEditor()
    #expect(editor.sshConfigNotes.isEmpty)  // no config file
    editor.setSSHFile(.config, path: "/Users/me/.ssh/config", bookmark: nil)
    #expect(editor.sshConfigNotes.isEmpty)  // not read yet
    editor.setSSHConfig(
        SSHConfigFile(parsing: "Include ~/.ssh/conf.d/*\nHost work\n  HostName w.internal\nMatch host x\n  User y\n"))
    #expect(
        editor.sshConfigNotes == [
            "Tallhorn doesn't follow Include or Match lines in this file.",
            "“bastion.example.com” isn't a Host in this file, so Tallhorn connects to it as a host name.",
        ])
    editor.ssh.host = "work"
    #expect(editor.sshConfigNotes == ["Tallhorn doesn't follow Include or Match lines in this file."])
    editor.setSSHConfig(SSHConfigFile(parsing: "Host work\n  HostName w\n  HostKeyAlias wk\n"))
    #expect(editor.sshConfigNotes == ["Tallhorn doesn't follow HostKeyAlias lines in this file."])
    editor.setSSHConfig(SSHConfigFile(parsing: "Host work\n  HostName w\n"))
    #expect(editor.sshConfigNotes.isEmpty)
    // Notes, never a reason not to save or test.
    editor.ssh.host = "elsewhere"
    #expect(editor.sshConfigNotes.count == 1 && editor.canSave && editor.canTest)
    editor.usesSSH = false
    #expect(editor.sshConfigNotes.isEmpty)
    editor.usesSSH = true
    // Another file: what was read of the old one is forgotten until it's read.
    editor.setSSHFile(.config, path: "/Users/me/.ssh/other", bookmark: nil)
    #expect(editor.sshConfig == nil && editor.sshConfigNotes.isEmpty)
}

@Test(
    "forgetting the trusted key also forgets one that can't be read; trusting a key replaces it", .spec("CONN-16"),
    .timeLimit(.minutes(3)))
func forgettingAnUnreadableKey() throws {
    var settings = SSHSettings(host: "b", username: "u")
    settings.hasUnreadableTrustedHostKey = true
    let editor = ConnectionEditorModel(
        editing: ConnectionProfile(name: "x", uri: "mongodb://db", ssh: settings), password: nil)
    #expect(editor.ssh.hasUnreadableTrustedHostKey && editor.trustedHostKeyWhenOpened == nil)
    #expect(try #require(editor.makeProfile()).profile.ssh?.hasUnreadableTrustedHostKey == true)  // kept as it is
    editor.trustHostKey(trusted)
    #expect(!editor.ssh.hasUnreadableTrustedHostKey && editor.ssh.trustedHostKey == trusted)
    editor.ssh.hasUnreadableTrustedHostKey = true
    editor.forgetHostKey()
    #expect(!editor.ssh.hasUnreadableTrustedHostKey && editor.ssh.trustedHostKey == nil)
}

@Test(
    "a copy starts with the original's tunnel and secrets, to save as its own", .spec("CONN-16"),
    .timeLimit(.minutes(3)))
func copiedTunnel() throws {
    let settings = SSHSettings(host: "b", username: "u", trustedHostKey: trusted)
    let editor = ConnectionEditorModel(
        uri: try MongoURI(parsing: "mongodb://db"), ssh: settings, sshSecrets: SSHSecrets(password: "pw"))
    #expect(editor.usesSSH && editor.ssh == settings && editor.trustedHostKeyWhenOpened == trusted)
    #expect(editor.sshSecretChanges == SSHSecretChanges(password: .set("pw")))  // nothing saved for the copy yet
}
