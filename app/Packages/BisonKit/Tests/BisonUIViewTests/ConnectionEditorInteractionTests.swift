import AppKit
import BisonAXID
import BisonDomain
import BisonFeatures
import BisonTestSupport
import Foundation
import SuiteCore
import SuiteSSH
import SuiteTestSupport
import SwiftUI
import Testing

@testable import BisonUI

private let size = CGSize(width: 620, height: 640)

/// A workspace with a new connection open in its editor.
@MainActor
private func newConnection(_ uri: String) throws -> (WorkspaceModel, ConnectionEditorModel) {
    let workspace = WorkspaceModel(connector: InMemoryDatabaseConnector(), fileAccess: FakeConnectionFileAccess())
    workspace.beginNewConnection()
    let editor = try #require(workspace.editor)
    editor.uriText = uri
    return (workspace, editor)
}

@MainActor
@Test(
    "Test Connection checks each step, and Add Connection saves the connection", .spec("CONN-01", "CONN-05"),
    .timeLimit(.minutes(3)))
func testThenAddConnection() async throws {
    let (workspace, editor) = try newConnection("mongodb://localhost:27017")
    editor.name = "Local"
    let view = await hostView(
        ConnectionEditorSheet(editor: editor, workspace: workspace), size: size, appearance: .light)
    press(AXID.NewConnection.test, in: view)
    try await waitUntil { !editor.testSteps.isEmpty && !editor.isTesting }
    #expect(editor.testSteps.allSatisfy { !$0.isFailure })
    await settle(view)
    press(AXID.NewConnection.add, in: view)
    try await waitUntil { workspace.editor == nil }
    #expect(workspace.connections.map(\.profile.name) == ["Local"])
}

@MainActor
@Test("Clear takes the CA file out of the connection", .spec("CONN-04"))
func clearCAFile() async throws {
    let (workspace, editor) = try newConnection("mongodb://db.example.com:27017/?tls=true")
    editor.edit { $0.tlsCAFile = "/Users/me/ca.pem" }
    editor.section = .tls
    #expect(editor.uri.path(of: .certificateAuthority) == "/Users/me/ca.pem")
    let view = await hostView(
        ConnectionEditorSheet(editor: editor, workspace: workspace), size: size, appearance: .light)
    press(label: "Clear", in: view)
    #expect(editor.uri.path(of: .certificateAuthority) == nil)
}

@MainActor
@Test(
    "the SSH section forgets a trusted key, lets TLS accept the tunnel's host name, and clears a key file",
    .spec("CONN-16"))
func sshSectionActions() async throws {
    let (_, editor) = try newConnection("mongodb://db.internal:27017/?tls=true")
    editor.usesSSH = true
    editor.ssh.host = "bastion.example.com"
    editor.ssh.username = "deploy"
    editor.ssh.authentication = .privateKey
    editor.setSSHFile(.privateKey, path: "/Users/me/.ssh/id_ed25519", bookmark: nil)
    editor.ssh.trustedHostKey = SSHHostKeyRecord(
        host: "bastion.example.com", port: 22, algorithm: "ssh-ed25519",
        fingerprint: "SHA256:uNiVztksCsDhcc0u9e8BujQXVUpKZIDTMczCvj3tD2s")
    #expect(editor.sshTLSChecksTunnelAddress)
    var chosen: [ConnectionEditorModel.SSHFile] = []
    let view = await hostView(
        ConnectionEditorSSHSection(editor: editor, choose: { chosen.append($0) }),
        size: CGSize(width: 560, height: 1_100), appearance: .light)

    press(AXID.NewConnection.sshForgetHostKey, in: view)
    #expect(editor.ssh.trustedHostKey == nil)
    press(AXID.NewConnection.sshAllowInvalidHostNames, in: view)
    #expect(editor.uri.tlsAllowInvalidHostnames && !editor.sshTLSChecksTunnelAddress)
    await settle(view)
    press(label: "Clear", in: view)
    #expect(editor.ssh.keyFilePath == nil)
    #expect(editor.sshProblem == "Choose the private key file.")
    #expect(chosen.isEmpty)  // nothing asked for a file panel
}

@MainActor
@Test(
    "connection colors appear in menus as colored swatches, not black template symbols", .spec("CONN-08"),
    .timeLimit(.minutes(3)))
func connectionColorsKeepTheirColorInMenus() async throws {
    let menu = try #require(
        await contextMenu(
            with: ForEach(ConnectionColor.allCases, id: \.self) { color in
                Button {
                } label: {
                    ConnectionColorLabel(color: color)
                }
            }))
    for color in ConnectionColor.allCases {
        let item = try #require(menu.items.first { $0.title == color.title }, "\(color)")
        let image = try #require(item.image, "\(color) has no swatch")
        // "None" stays a symbol that follows the text color; every real color draws in its own color.
        #expect(image.isTemplate == (color == .none), "\(color)")
    }
}

@MainActor
@Test(
    "a password pasted with the connection string survives leaving the field and switching sections, and is saved",
    .spec("CONN-01", "CONN-06"), .timeLimit(.minutes(3)))
func pastedPasswordIsKept() async throws {
    let (workspace, editor) = try newConnection("")
    let view = await hostView(
        ConnectionEditorSheet(editor: editor, workspace: workspace), size: size, appearance: .light)
    typeText("mongodb://reviewer:s3cret@db.example.com:27017/?authSource=admin", into: AXID.NewConnection.uri, in: view)
    await settle(view)
    #expect(editor.password == "s3cret", "taken out of the text into the password field")
    #expect(!editor.uriText.contains("s3cret"))

    // Leaving the field ends its editing session, which hands SwiftUI the field's own text again.
    view.window?.makeFirstResponder(nil)
    await settle(view)
    #expect(editor.password == "s3cret")

    #expect(selectSegment("Authentication", in: view))
    await settle(view)
    #expect(editor.password == "s3cret")
    #expect(selectSegment("General", in: view))
    await settle(view)
    #expect(editor.password == "s3cret")

    press(AXID.NewConnection.add, in: view)
    try await waitUntil { workspace.editor == nil }
    // A memory-only workspace keeps the password in the saved connection's string (the Keychain otherwise).
    #expect(workspace.connections.last?.profile.uri.contains("reviewer:s3cret@") == true)
}
