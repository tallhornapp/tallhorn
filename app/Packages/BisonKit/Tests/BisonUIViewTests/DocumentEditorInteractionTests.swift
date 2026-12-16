import AppKit
import BSONCore
import BisonAXID
import BisonDomain
import BisonFeatures
import BisonTestSupport
import Foundation
import SuiteCore
import SuiteTestSupport
import SwiftUI
import Testing

@testable import BisonUI

private let ns = MongoNamespace(database: "qa_shop", collection: "orders")
private let person: BSONDocument = ["_id": 1, "name": "Ann", "price": 15.0, "plan": "pro"]
private let size = CGSize(width: 760, height: 620)

/// The editor for the only document of qa_shop.orders on a scripted server.
@MainActor
private func editing(projection: String = "", document: BSONDocument = person) async throws -> (
    DocumentEditorModel, ScriptedDatabaseConnector
) {
    let connector = ScriptedDatabaseConnector(documents: [ns: [document]])
    let client = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let model = DocumentsModel(
        namespace: ns, client: client, draft: QueryDraft(projection: projection), clock: TestClock())
    await model.run()
    model.edit(row: 0)
    return (try #require(model.editor), connector)
}

@MainActor
private func field(_ key: String, of editor: DocumentEditorModel) throws -> EditableDocument.NodeID {
    try #require(editor.document.children(of: nil).first { editor.document[$0]?.key == key })
}

@MainActor
@Test("Save writes the changed field; Add Field adds one to edit", .spec("EDT-01", "EDT-03"), .timeLimit(.minutes(3)))
func saveAndAddField() async throws {
    let (editor, connector) = try await editing()
    let view = await hostView(DocumentEditorSheet(editor: editor, onClose: {}), size: size, appearance: .light)
    let fields = editor.document.children(of: nil).count
    // The button keeps its own identifier: the tree's isn't put on the whole sheet section around it.
    #expect(hostedElement(AXID.Editor.addField, in: view) != nil)
    press(AXID.Editor.addField, in: view)
    #expect(editor.document.children(of: nil).count == fields + 1)
    try editor.document.delete(try #require(editor.document.children(of: nil).last))

    editor.setPendingText("20", for: try field("price", of: editor))
    editor.commitText(for: try field("price", of: editor))
    await settle(view)
    press(AXID.Editor.save, in: view)
    try await waitUntil { editor.didSave }
    #expect(connector.documents(in: ns).first?["price"] == .double(20))
    #expect(connector.documents(in: ns).first?["name"] == .string("Ann"))
}

@MainActor
@Test(
    "a save that finds the document changed says so, and Load Server Version starts again from it", .spec("EDT-03"),
    .timeLimit(.minutes(3)))
func conflictLoadsServerVersion() async throws {
    let (editor, connector) = try await editing()
    editor.setPendingText("20", for: try field("price", of: editor))
    editor.commitText(for: try field("price", of: editor))
    // Someone else changes the price meanwhile.
    connector.setDocuments([ns: [["_id": 1, "name": "Ann", "price": 30.0, "plan": "pro"]]])
    var replacement: DocumentEditorModel?
    let view = await hostView(
        DocumentEditorSheet(editor: editor, onClose: {}, onReplace: { replacement = $0 }), size: size,
        appearance: .light)
    press(AXID.Editor.save, in: view)
    try await waitUntil { editor.conflict != nil }
    #expect(connector.documents(in: ns).first?["price"] == .double(30))  // nothing overwritten
    await settle(view)
    press(label: "Load Server Version", in: view)
    let fresh = try #require(replacement)
    #expect(fresh.document[try field("price", of: fresh)]?.value == .double(30))
}

@MainActor
@Test("Try Again reads a projected document that couldn't be read", .spec("EDT-01"), .timeLimit(.minutes(3)))
func tryAgainReadsTheDocument() async throws {
    let (editor, connector) = try await editing(projection: "{ name: 1 }")
    connector.failFind(with: Problem(title: "Not authorized", message: "find denied"))
    await editor.loadIfNeeded()
    #expect(editor.loading != .loaded)
    let view = await hostView(DocumentEditorSheet(editor: editor, onClose: {}), size: size, appearance: .light)
    connector.failFind(with: nil)
    press(label: "Try Again", in: view)
    try await waitUntil { editor.loading == .loaded }
    #expect(editor.document.children(of: nil).count == person.count)  // the whole document, not the projection
}

// QA F-M7-3, F-M7-7: an object's row was one button to VoiceOver, and symbol names were read as labels.
@MainActor
@Test(
    "an object's name, type and actions are separate controls, and its disclosure opens it", .spec("EDT-01"),
    .timeLimit(.minutes(3)))
func objectRowsAreSeparateControls() async throws {
    let (editor, _) = try await editing(document: ["_id": 1, "dims": ["w": 1.5]])
    let view = await hostView(DocumentEditorSheet(editor: editor, onClose: {}), size: size, appearance: .light)
    #expect(hostedElement(AXID.Editor.disclosure, in: view)?.label == "Expand “dims”")
    #expect(!hostedElements(in: view).contains { $0.value == "w" })
    press(AXID.Editor.disclosure, in: view)
    await settle(view)
    #expect(hostedElement(AXID.Editor.disclosure, in: view)?.label == "Collapse “dims”")
    let elements = hostedElements(in: view)
    #expect(elements.contains { $0.value == "dims" && $0.role == "AXTextField" })  // the name is its own field
    #expect(elements.contains { $0.value == "w" })  // the nested field
    let actions = elements.filter { $0.identifier == AXID.Editor.fieldActions }
    #expect(actions.count >= 2 && actions.allSatisfy { $0.label == "Field actions" })
    #expect(!elements.contains { $0.label.hasSuffix(".fill") || $0.identifier.hasSuffix(".circle") })
    press(AXID.Editor.disclosure, in: view)
    await settle(view)
    #expect(!hostedElements(in: view).contains { $0.value == "w" })
}
