import AppKit
import BisonAXID
import BisonDomain
import BisonFeatures
import BisonTestSupport
import Foundation
import SnapshotTesting
import SuiteCore
import SuiteSSH
import SuiteTestSupport
import SwiftUI
import Testing

@testable import BisonUI

@MainActor
private func snapshot(
    _ view: some View, _ name: String, _ appearance: SnapshotAppearance, size: CGSize, testName: String = #function
) {
    assertHostedSnapshot(
        of: view, size: size, appearance: appearance, as: .image(precision: 0.995, perceptualPrecision: 0.98),
        named: "\(name)-\(appearance.rawValue)", testName: testName)
}

private let trustedKey = SSHHostKeyRecord(
    host: "bastion.example.com", port: 22, algorithm: "ssh-ed25519",
    fingerprint: "SHA256:uNiVztksCsDhcc0u9e8BujQXVUpKZIDTMczCvj3tD2s")

/// An editor on the SSH section of a new connection.
@MainActor
private func sshEditor(_ uri: String) throws -> ConnectionEditorModel {
    let workspace = WorkspaceModel(connector: ScriptedDatabaseConnector(), fileAccess: FakeConnectionFileAccess())
    workspace.beginNewConnection()
    let editor = try #require(workspace.editor)
    editor.uriText = uri
    editor.section = .ssh
    return editor
}

/// The section on its own: the sheet around it is in MainWindowSnapshotTests, and its connection string field's
/// height wobbles by a point between runs.
@MainActor
private func section(_ editor: ConnectionEditorModel) -> some View {
    ConnectionEditorSSHSection(editor: editor, choose: { _ in })
}

@MainActor
@Test(
    "the SSH section: off, then a key, a trusted host key, and what to know before connecting", .tags(.snapshot),
    .spec("CONN-16"), .timeLimit(.minutes(3)), arguments: SnapshotAppearance.allCases)
func sshSection(appearance: SnapshotAppearance) throws {
    let editor = try sshEditor("mongodb://db1.internal:27017,db2.internal:27017/?replicaSet=rs0&tls=true")
    snapshot(section(editor), "off", appearance, size: CGSize(width: 560, height: 180))
    editor.usesSSH = true
    editor.ssh.host = "bastion.example.com"
    editor.ssh.username = "deploy"
    editor.ssh.authentication = .privateKey
    editor.setSSHFile(.privateKey, path: "/Users/me/.ssh/id_ed25519", bookmark: nil)
    editor.setSSHFile(.config, path: "/Users/me/.ssh/config", bookmark: nil)
    editor.ssh.trustedHostKey = trustedKey
    #expect(editor.sshNote != nil && editor.sshTLSChecksTunnelAddress && editor.sshProblem == nil)
    snapshot(section(editor), "key", appearance, size: CGSize(width: 560, height: 1_060))
}

@MainActor
@Test(
    "an SSH connection that failed says why, with the raw error under Details", .tags(.snapshot), .spec("CONN-16"),
    .timeLimit(.minutes(3)))
func failedTunnelDetail() async {
    let tunnels = FakeSSHTunnelOpener()
    let changed = Problem(
        title: "SSH host key has changed",
        message: "The server identified itself with a different key than before.",
        recoverySuggestion: "Only if the server's administrator confirms the key was replaced: forget it in SSH.",
        details: "expected SHA256:fakeFakeFake, got SHA256:otherOtherOther (ssh-ed25519)")
    tunnels.fail(at: .sshHostKey, with: changed)
    var ssh = SSHSettings(host: "bastion.example.com", username: "deploy")
    ssh.trustedHostKey = FakeSSHTunnelOpener.key(host: "bastion.example.com", port: 22)
    let profile = ConnectionProfile(name: "Orders", uri: "mongodb://db.internal:27017", ssh: ssh)
    let model = WorkspaceModel(
        connections: [profile], connector: ScriptedDatabaseConnector(), fileAccess: FakeConnectionFileAccess(),
        tunnels: tunnels)
    await model.connect(profile.id)
    #expect(model.node(profile.id)?.state == .failed(changed))
    model.selection = .connection(profile.id)
    snapshot(DetailView(model: model), "hostKeyChanged", .light, size: CGSize(width: 600, height: 420))
}

@MainActor
@Test(
    "the SSH section notes what Tallhorn doesn't follow in the config file, and a saved key it can't read",
    .tags(.snapshot), .spec("CONN-16"), .timeLimit(.minutes(3)), arguments: SnapshotAppearance.allCases)
func sshSectionNotes(appearance: SnapshotAppearance) throws {
    let editor = try sshEditor("mongodb://db.internal:27017")
    editor.usesSSH = true
    editor.ssh.host = "work"
    editor.setSSHFile(.config, path: "/Users/me/.ssh/config", bookmark: nil)
    editor.setSSHConfig(SSHConfigFile(parsing: "Include ~/.ssh/conf.d/*\nMatch host *.corp\n  User me\n"))
    editor.ssh.hasUnreadableTrustedHostKey = true
    #expect(editor.sshConfigNotes.count == 2 && editor.sshProblem == nil)
    snapshot(section(editor), "notes", appearance, size: CGSize(width: 560, height: 960))
}

@MainActor
@Test(
    "what the tunnel still needs is said in the SSH section", .tags(.snapshot), .spec("CONN-16"),
    .timeLimit(.minutes(3)))
func sshSectionProblem() throws {
    let editor = try sshEditor("mongodb+srv://cluster0.example.net")
    editor.usesSSH = true
    editor.sshPassword = "secret"
    #expect(editor.sshProblem != nil && !editor.canSave && !editor.sshTLSChecksTunnelAddress)
    snapshot(section(editor), "srvRefused", .light, size: CGSize(width: 560, height: 820))
    // The SSH password sits only in a secure field: never in a plain text field.
    let host = snapshotHost(section(editor), size: CGSize(width: 560, height: 820), appearance: .light)
    let fields = host.descendants(of: NSTextField.self)
    #expect(fields.contains { $0 is NSSecureTextField && $0.stringValue == "secret" })
    #expect(!fields.contains { !($0 is NSSecureTextField) && $0.stringValue.contains("secret") })
}

@MainActor
@Test(
    "the host-key question shows the server, key type and fingerprint", .tags(.snapshot), .spec("CONN-16"),
    .timeLimit(.minutes(3)), arguments: SnapshotAppearance.allCases)
func hostKeyPrompt(appearance: SnapshotAppearance) {
    let prompt = HostKeyPrompt(connection: "Orders (production)", key: trustedKey, surface: .mainWindow)
    snapshot(
        HostKeyPromptSheet(prompt: prompt, answer: { _ in }), "firstConnection", appearance,
        size: CGSize(width: 560, height: 320))
    guard appearance == .light else { return }
    // A server on another port names it.
    var onPort = trustedKey
    onPort.port = 2222
    snapshot(
        HostKeyPromptSheet(
            prompt: HostKeyPrompt(connection: "x", key: onPort, surface: .sheet(UUID())), answer: { _ in }),
        "otherPort", appearance, size: CGSize(width: 560, height: 320))
}

@MainActor
@Test(
    "a question about another server than the one trusted before says so; an IPv6 server shows in brackets",
    .tags(.snapshot), .spec("CONN-16"), .timeLimit(.minutes(3)))
func hostKeyPromptAfterAServerChange() {
    let ipv6 = SSHHostKeyRecord(
        host: "fd00::2", port: 2222, algorithm: "ecdsa-sha2-nistp256",
        fingerprint: "SHA256:Q1w2E3r4T5y6U7i8O9p0A1s2D3f4G5h6J7k8L9z0X1c")
    let prompt = HostKeyPrompt(connection: "Orders", key: ipv6, previous: trustedKey, surface: .mainWindow)
    snapshot(
        HostKeyPromptSheet(prompt: prompt, answer: { _ in }), "otherServer", .light,
        size: CGSize(width: 560, height: 340))
}

@MainActor
@Test(
    "a tunnel restarting after a drop shows on the connection's row", .tags(.snapshot), .spec("CONN-16"),
    .timeLimit(.minutes(3)))
func reconnectingIndicator() {
    let lost = Problem(title: "SSH connection lost", message: "The tunnel to the SSH server stopped working.")
    let row = HStack {
        ConnectionStateIndicator(state: .connected, tunnel: .reconnecting(attempt: 2, problem: lost))
        ConnectionStateIndicator(state: .connected, tunnel: .up)
        ConnectionStateIndicator(state: .connected)
    }
    .padding()
    snapshot(row, "reconnecting", .light, size: CGSize(width: 120, height: 40))
}

extension NSView {
    fileprivate func descendants<T: NSView>(of type: T.Type) -> [T] {
        subviews.flatMap { ($0 as? T).map { [$0] } ?? [] + $0.descendants(of: type) }
    }
}
