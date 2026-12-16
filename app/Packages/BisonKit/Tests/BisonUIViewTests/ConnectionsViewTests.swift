import AppKit
import BisonAXID
import BisonDomain
import BisonFeatures
import BisonTestSupport
import Foundation
import SnapshotTesting
import SuiteCore
import SuiteTestSupport
import SwiftUI
import Testing

@testable import BisonUI

@MainActor
private func snapshot(_ view: some View, _ name: String, size: CGSize, testName: String = #function) {
    assertHostedSnapshot(
        of: view, size: size, appearance: .light, as: .image(precision: 0.995, perceptualPrecision: 0.98), named: name,
        testName: testName)
}

extension NSView {
    fileprivate func descendants<T: NSView>(of type: T.Type) -> [T] {
        subviews.flatMap { ($0 as? T).map { [$0] } ?? [] + $0.descendants(of: type) }
    }
}

/// An editor on the Agents section, limited to the databases in `names`.
@MainActor
private func agentsEditor(names: String) throws -> (WorkspaceModel, ConnectionEditorModel) {
    let workspace = WorkspaceModel(connector: ScriptedDatabaseConnector())
    workspace.beginNewConnection()
    let editor = try #require(workspace.editor)
    editor.section = .agents
    editor.agentLevel = .read
    editor.limitsAgentDatabases = true
    editor.agentDatabasesText = names
    return (workspace, editor)
}

@MainActor
@Test("Return in the database names starts the next name; it doesn't save the sheet", .spec("MCP-02"))
func returnInDatabaseNamesAddsALine() throws {
    let (workspace, editor) = try agentsEditor(names: "sales")
    let host = snapshotHost(
        ConnectionEditorSheet(editor: editor, workspace: workspace), size: CGSize(width: 620, height: 640),
        appearance: .light)
    let names = try #require(
        host.descendants(of: NSTextView.self).first {
            $0.accessibilityIdentifier() == AXID.NewConnection.agentDatabases
        })
    let window = try #require(names.window)
    window.makeFirstResponder(names)
    names.setSelectedRange(NSRange(location: ("sales" as NSString).length, length: 0))
    let returnKey = try #require(
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
    window.sendEvent(returnKey)
    names.insertText("analytics", replacementRange: names.selectedRange())
    #expect(editor.agentDatabasesText == "sales\nanalytics")
    #expect(editor.agentDatabases == ["sales", "analytics"])
    #expect(workspace.editor === editor && workspace.connections.isEmpty)  // still open, nothing saved
    #expect(!names.isAutomaticQuoteSubstitutionEnabled && !names.isAutomaticTextReplacementEnabled)
}

@MainActor
@Test(
    "\"Only These\" with no names says so next to the list, and Save waits for a name", .tags(.snapshot),
    .spec("MCP-02"))
func emptyDatabaseListWarning() throws {
    let (workspace, editor) = try agentsEditor(names: "")
    #expect(!editor.canSave && editor.connectionStringMessage == nil)  // said in the Agents section, not twice
    snapshot(
        ConnectionEditorSheet(editor: editor, workspace: workspace), "agentsNoDatabases",
        size: CGSize(width: 620, height: 640))
    editor.section = .general  // elsewhere, the message moves under the connection string
    #expect(editor.connectionStringMessage == editor.agentDatabasesProblem)
    snapshot(
        ConnectionEditorSheet(editor: editor, workspace: workspace), "generalNoDatabases",
        size: CGSize(width: 620, height: 640))
}

@MainActor
@Test("the TLS section offers a CA file and a client certificate, each kept with a bookmark", .spec("CONN-04"))
func tlsFileRows() async throws {
    let files = FakeConnectionFileAccess()
    let workspace = WorkspaceModel(connector: ScriptedDatabaseConnector(), fileAccess: files)
    workspace.beginNewConnection()
    let editor = try #require(workspace.editor)
    editor.uriText = "mongodb://db.example.com/?tls=true"
    editor.section = .tls
    await workspace.chooseEditorFile(.clientCertificate, .success(URL(fileURLWithPath: "/Users/me/client.pem")))
    snapshot(
        ConnectionEditorSheet(editor: editor, workspace: workspace), "clientCertificate",
        size: CGSize(width: 600, height: 620))
    #expect(editor.uri.tlsCertificateKeyFile == "/Users/me/client.pem")
    #expect(editor.currentFileBookmarks.keys.sorted() == ["/Users/me/client.pem"])
}

@MainActor
@Test(
    "filtering opens only databases whose collections are loaded: no spinner waits forever", .tags(.snapshot),
    .spec("UI-02"))
func sidebarFilterLeavesUnloadedDatabasesClosed() async {
    let local = ConnectionProfile(name: "Local", uri: "mongodb://localhost:27017")
    let model = WorkspaceModel(connections: [local], connector: ScriptedDatabaseConnector())
    await model.setExpanded(true, connection: local.id)
    await model.setExpanded(true, database: "qa_shop", connection: local.id)
    model.filterText = "qa"  // matches every database's name; only qa_shop has its collections listed
    snapshot(SidebarView(model: model), "filteredUnloaded", size: CGSize(width: 280, height: 360))
}
