import BSONCore
import BisonDomain
import BisonFeatures
import BisonTestSupport
import SnapshotTesting
import SuiteCore
import SuiteTestSupport
import SwiftUI
import Testing

@testable import BisonUI

private let ns = MongoNamespace(database: "qa_shop", collection: "orders")

@MainActor
private func snapshot(_ view: some View, _ name: String, size: CGSize, testName: String = #function) {
    assertHostedSnapshot(
        of: view, size: size, appearance: .light, as: .image(precision: 0.99, perceptualPrecision: 0.98), named: name,
        testName: testName)
}

@MainActor
private func documents(connection: ConnectionSafetyFlags = ConnectionSafetyFlags()) async throws -> DocumentsModel {
    let connector = ScriptedDatabaseConnector()
    let client = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let model = DocumentsModel(namespace: ns, client: client, connection: connection, clock: TestClock())
    await model.run()
    return model
}

@MainActor
@Test(
    "the document editor: tree with a change, raw EJSON, and insert", .tags(.snapshot),
    .spec("EDT-01", "EDT-02", "EDT-03"))
func editorSheet() async throws {
    let model = try await documents()
    model.edit(row: 0)
    let editor = try #require(model.editor)
    let status = try #require(editor.document.children(of: nil).first { editor.document[$0]?.key == "status" })
    try editor.document.setText("paid", for: status)
    snapshot(DocumentEditorSheet(editor: editor, onClose: {}), "tree", size: CGSize(width: 760, height: 620))
    editor.setRawMode(true)
    snapshot(DocumentEditorSheet(editor: editor, onClose: {}), "raw", size: CGSize(width: 760, height: 620))
    model.insertDocument()
    let insert = try #require(model.editor)
    snapshot(DocumentEditorSheet(editor: insert, onClose: {}), "insert", size: CGSize(width: 760, height: 560))
}

@MainActor
@Test("confirmations: delete, and typed confirmation on production", .tags(.snapshot), .spec("EDT-05", "CONN-08"))
func confirmSheets() async throws {
    let model = try await documents()
    model.selection = [0, 1, 2]
    await model.deleteSelected()
    let pending = try #require(model.gate.pending)
    snapshot(
        ConfirmWriteSheet(pending: pending, onConfirm: { _ in }, onCancel: {}), "delete",
        size: CGSize(width: 520, height: 330))

    let production = try await documents(connection: ConnectionSafetyFlags(environment: .production))
    production.selection = [0, 1]
    await production.deleteSelected()
    let typed = try #require(production.gate.pending)
    #expect(typed.requiredTyping == "orders")
    snapshot(
        ConfirmWriteSheet(pending: typed, onConfirm: { _ in }, onCancel: {}), "typed",
        size: CGSize(width: 520, height: 400))
}

private let typed: BSONDocument = [
    "_id": 1, "active": true, "note": .null, "address": ["city": "Kyiv"],
    "tags": .array(BSONDocument(array: ["a", "b"])), "status": "new",
]
private let typedChanged: BSONDocument = [
    "_id": 1, "active": true, "note": .null, "address": ["city": "Kyiv"],
    "tags": .array(BSONDocument(array: ["a", "b"])), "status": "shipped",
]

@MainActor
private func editing(_ document: BSONDocument = typed) async throws -> (DocumentsModel, ScriptedDatabaseConnector) {
    let connector = ScriptedDatabaseConnector(documents: [ns: [document]])
    let client = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let model = DocumentsModel(namespace: ns, client: client, clock: TestClock())
    await model.run()
    model.edit(row: 0)
    return (model, connector)
}

@MainActor
@Test(
    "the editor tree shows every kind of value, and says when nothing changed yet", .tags(.snapshot),
    .spec("EDT-01", "EDT-03"))
func editorValueKinds() async throws {
    let (model, _) = try await editing()
    let editor = try #require(model.editor)
    #expect(!editor.hasChanges)
    #expect(try editor.pendingUpdate().get() == nil)
    snapshot(DocumentEditorSheet(editor: editor, onClose: {}), "kinds", size: CGSize(width: 760, height: 620))
}

@MainActor
@Test(
    "saving over a server-side change or delete shows the conflict, and Load Server Version starts over",
    .tags(.snapshot), .spec("EDT-03"))
func editorConflicts() async throws {
    let (model, connector) = try await editing()
    let editor = try #require(model.editor)
    let status = try #require(editor.document.children(of: nil).first { editor.document[$0]?.key == "status" })
    try editor.document.setText("paid", for: status)
    connector.setDocuments([ns: [typedChanged]])
    #expect(!(await editor.save()))
    guard case .changed(let current)? = editor.conflict else {
        Issue.record("expected a changed conflict, got \(String(describing: editor.conflict))")
        return
    }
    #expect(current["status"] == "shipped" && editor.gate.problem != nil)
    snapshot(DocumentEditorSheet(editor: editor, onClose: {}), "changed", size: CGSize(width: 760, height: 660))
    let fresh = try #require(editor.reloadFromServer())
    #expect(fresh.conflict == nil && fresh.document.document["status"] == "shipped")

    connector.setDocuments([ns: []])
    #expect(!(await editor.save()))
    #expect(editor.conflict == .deleted)
    snapshot(DocumentEditorSheet(editor: editor, onClose: {}), "deleted", size: CGSize(width: 760, height: 660))
}

@MainActor
@Test(
    "raw Extended JSON that doesn't parse is flagged, and the changes can't be previewed", .tags(.snapshot),
    .spec("EDT-02"))
func editorRawError() async throws {
    let (model, _) = try await editing()
    let editor = try #require(model.editor)
    #expect(editor.setRawMode(true))
    editor.rawText = "{ \"_id\": 1, "
    #expect(!editor.setRawMode(false))
    #expect(editor.rawError != nil)
    guard case .failure = editor.pendingUpdate() else {
        Issue.record("expected the diff preview to fail")
        return
    }
    snapshot(DocumentEditorSheet(editor: editor, onClose: {}), "rawError", size: CGSize(width: 760, height: 560))
}
