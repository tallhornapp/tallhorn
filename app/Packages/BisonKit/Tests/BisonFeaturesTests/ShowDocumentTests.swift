import BSONCore
import BisonDomain
import BisonMCP
import BisonTestSupport
import Foundation
import SuiteCore
import SuiteTestSupport
import Testing

@testable import BisonFeatures

private let orders = MongoNamespace(database: "qa_shop", collection: "orders")

private func makeController() async throws -> (
    WorkspaceAppController, WorkspaceModel, UUID, ScriptedDatabaseConnector, BSONValue
) {
    let profile = ConnectionProfile(name: "Local", uri: "mongodb://h", agentLevel: .read)
    let connector = ScriptedDatabaseConnector()
    let workspace = WorkspaceModel(connections: [profile], connector: connector)
    await workspace.connect(profile.id)
    let sample = try #require(connector.documents(in: orders).first?["_id"])
    return (
        WorkspaceAppController(driver: WorkspaceAppDriver(workspace: workspace)), workspace, profile.id, connector,
        sample
    )
}

private func openDocuments(_ workspace: WorkspaceModel) throws -> DocumentsModel {
    try #require(workspace.activeTab.flatMap { workspace.documents(for: $0) })
}

@Test("show_document opens the document read-only until the user unlocks it", .spec("MCP-37"))
func showDocumentIsReadOnly() async throws {
    let (controller, workspace, id, connector, sample) = try await makeController()
    let outcome = try await controller.showDocument(id.uuidString, namespace: orders, id: sample, activate: false)
    #expect(outcome.found)
    let documents = try openDocuments(workspace)
    let editor = try #require(documents.editor)
    #expect(editor.isLocked && editor.document.document["_id"] == sample)
    #expect(documents.draft.filter.contains("$eq"))
    let status = try #require(editor.document.children(of: nil).first { editor.document[$0]?.key == "status" })
    try editor.document.setText("refunded", for: status)
    #expect(!(await editor.save()))
    #expect(connector.calls.writes.isEmpty)
    editor.unlock()
    #expect(await editor.save())
    #expect(connector.calls.writes.count == 1)
}

@Test("show_document never replaces an editor holding unsaved work", .spec("MCP-37"))
func showDocumentKeepsUnsavedWork() async throws {
    let (controller, workspace, id, connector, sample) = try await makeController()
    _ = try await controller.openCollection(id.uuidString, namespace: orders, view: .documents, activate: false)
    let documents = try openDocuments(workspace)
    await documents.run()
    documents.edit(row: 1)
    let editor = try #require(documents.editor)
    let status = try #require(editor.document.children(of: nil).first { editor.document[$0]?.key == "status" })
    editor.setPendingText("typed but not saved", for: status)
    let finds = connector.calls.finds.count

    let refusal = await #expect(throws: AppControlError.self) {
        _ = try await controller.showDocument(id.uuidString, namespace: orders, id: sample, activate: false)
    }
    guard case .unavailable(let message)? = refusal else {
        Issue.record("expected unavailable, got \(String(describing: refusal))")
        return
    }
    #expect(message.contains("unsaved changes"))
    #expect(documents.editor === editor && connector.calls.finds.count == finds)  // nothing ran or changed

    // Without unsaved work (the text typed back to what it was), the agent's document replaces the editor.
    let saved = try #require(editor.document[status]?.value)
    editor.setPendingText(EditableValue.editText(for: saved, timeZone: editor.timeZone), for: status)
    #expect(!editor.hasUnsavedChanges)
    #expect(try await controller.showDocument(id.uuidString, namespace: orders, id: sample, activate: false).found)
    #expect(documents.editor !== editor && documents.editor?.isLocked == true)
}

@Test("show_document doesn't hide a write the user is confirming", .spec("MCP-37"))
func showDocumentKeepsPendingConfirmation() async throws {
    let (controller, workspace, id, connector, sample) = try await makeController()
    _ = try await controller.openCollection(id.uuidString, namespace: orders, view: .documents, activate: false)
    let documents = try openDocuments(workspace)
    await documents.run()
    documents.selection = [0]
    await documents.deleteSelected()  // deletes always ask first
    let pending = try #require(documents.gate.pending)
    await #expect(throws: AppControlError.self) {
        _ = try await controller.showDocument(id.uuidString, namespace: orders, id: sample, activate: false)
    }
    #expect(documents.gate.pending?.id == pending.id && documents.editor == nil)
    #expect(connector.calls.writes.isEmpty)
}

@Test("show_document looks up an exact _id only, so found can't search _ids", .spec("MCP-35"))
func showDocumentExactIdentifier() async throws {
    let (controller, workspace, id, connector, sample) = try await makeController()
    let refused: [BSONValue] = [
        .regex(BSONRegex(pattern: "^user", options: "")), .array(BSONDocument(array: [sample])), .undefined,
        ["$gt": ""], ["a": ["$ne": 1]], ["a": .array(BSONDocument(array: [["$gt": 1]]))],
    ]
    for value in refused {
        await #expect(throws: AppControlError.self, "\(value)") {
            _ = try await controller.showDocument(id.uuidString, namespace: orders, id: value, activate: false)
        }
    }
    #expect(connector.calls.finds.isEmpty)

    // A document `_id` is matched as a value: `$eq` compares it whole instead of reading it as operators.
    let compound: BSONValue = ["a": 1, "r": .regex(BSONRegex(pattern: "x", options: ""))]
    #expect(!(try await controller.showDocument(id.uuidString, namespace: orders, id: compound, activate: false).found))
    #expect(connector.calls.finds.last?.filter == ["_id": ["$eq": compound]])
    #expect(try await controller.showDocument(id.uuidString, namespace: orders, id: sample, activate: false).found)
    #expect(connector.calls.finds.last?.filter == ["_id": ["$eq": sample]])
    #expect(try openDocuments(workspace).editor != nil)
}

@Test("show_document reports a failed lookup instead of opening a row of the previous results", .spec("MCP-37"))
func showDocumentFailedLookup() async throws {
    let (controller, workspace, id, connector, sample) = try await makeController()
    _ = try await controller.showQuery(
        id.uuidString, namespace: orders, query: .find(FindQuery()), execute: true, activate: false)
    let documents = try openDocuments(workspace)
    #expect(documents.lastPage?.documents.isEmpty == false)
    connector.failFind(with: Problem(title: "Not authorized", message: "find denied"))
    let error = await #expect(throws: AppControlError.self) {
        _ = try await controller.showDocument(id.uuidString, namespace: orders, id: sample, activate: false)
    }
    #expect(error == .failed("Not authorized"))
    #expect(documents.editor == nil)
}

@Test("show_document doesn't open a row of a query that replaced its own", .spec("MCP-37"))
func showDocumentQueryReplaced() async throws {
    let (controller, workspace, id, connector, sample) = try await makeController()
    _ = try await controller.openCollection(id.uuidString, namespace: orders, view: .documents, activate: false)
    let documents = try openDocuments(workspace)
    connector.holdNextFind()
    let shown = Task {
        try await controller.showDocument(id.uuidString, namespace: orders, id: sample, activate: false)
    }
    try await waitWhile { !connector.isHoldingFind }
    // The user runs their own query in the same tab while the agent's is still running.
    documents.draft = QueryDraft(filter: "{ status: 'paid' }")
    await documents.run()
    connector.releaseFind()
    let outcome = try await shown.value
    #expect(!outcome.found)
    #expect(documents.editor == nil)
}

@Test("show_document doesn't replace an editor the user started typing in while its query ran", .spec("MCP-37"))
func showDocumentWhileUserStartsEditing() async throws {
    let (controller, workspace, id, connector, sample) = try await makeController()
    _ = try await controller.openCollection(id.uuidString, namespace: orders, view: .documents, activate: false)
    let documents = try openDocuments(workspace)
    await documents.run()
    connector.holdNextFind()
    let shown = Task {
        try await controller.showDocument(id.uuidString, namespace: orders, id: sample, activate: false)
    }
    try await waitWhile { !connector.isHoldingFind }
    // Meanwhile the user opens a document from the results still on screen and types into it.
    documents.edit(row: 0)
    let editor = try #require(documents.editor)
    await editor.loadIfNeeded()  // rows on screen while a query runs are read whole first
    let status = try #require(editor.document.children(of: nil).first { editor.document[$0]?.key == "status" })
    editor.setPendingText("typed meanwhile", for: status)
    connector.releaseFind()
    await #expect(throws: AppControlError.self) { _ = try await shown.value }
    #expect(documents.editor === editor && !editor.isLocked)
}

@Test("only exact _id values pass", .spec("MCP-35"))
func exactIdentifierRule() {
    #expect(WorkspaceAppDriver.isExactIdentifier(.objectId(ObjectId(hex: "650000000000000000000001")!)))
    #expect(WorkspaceAppDriver.isExactIdentifier(["a": .array(BSONDocument(array: [1, 2]))]))
    #expect(WorkspaceAppDriver.isExactIdentifier(.minKey))
    #expect(!WorkspaceAppDriver.isExactIdentifier(["a": ["b": ["$gt": 1]]]))
    #expect(!WorkspaceAppDriver.isExactIdentifier(.regex(BSONRegex(pattern: ".", options: "i"))))
}
