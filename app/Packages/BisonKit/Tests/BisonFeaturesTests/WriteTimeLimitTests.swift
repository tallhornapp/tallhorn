import BSONCore
import BisonDomain
import BisonFeatures
import BisonTestSupport
import Foundation
import SuiteCore
import SuiteTestSupport
import Testing

private let ns = MongoNamespace(database: "qa_shop", collection: "orders")

/// Ten minutes, the longest query time limit Settings offers. UI writes and explains run under the user's limit, not
/// a fixed 60 s: a long write stopped at a limit the user didn't choose is left half applied.
private let tenMinutes: Int32 = 600_000

private func documentsModel(maxTimeMS: Int32 = tenMinutes) async throws
    -> (DocumentsModel, ScriptedDatabaseConnector)
{
    let connector = ScriptedDatabaseConnector()
    let client = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let model = DocumentsModel(namespace: ns, client: client, maxTimeMS: maxTimeMS, clock: TestClock())
    await model.run()
    return (model, connector)
}

private func field(_ name: String, in editor: DocumentEditorModel) throws -> EditableDocument.NodeID {
    try #require(editor.document.children(of: nil).first { editor.document[$0]?.key == name })
}

@Test("the document editor, inline edits and deletes write under the user's time limit", .spec("EDT-03", "EDT-05"))
func documentWritesCarryTheTimeLimit() async throws {
    let (model, connector) = try await documentsModel()
    model.edit(row: 0)
    let editor = try #require(model.editor)
    try editor.document.setText("paid", for: try field("status", in: editor))
    #expect(await editor.save())

    model.insertDocument()
    let inserted = try #require(model.editor)
    try inserted.document.addField(named: "note", value: "hello")
    #expect(await inserted.save())

    // Rows the editor didn't change, so these writes' conflict guards hold.
    let row = try #require(model.document(at: 1).flatMap(DocumentsModel.rowID(of:)))
    #expect(await model.updateCell(rowID: row, key: "status", text: "archived"))

    model.selection = [2]
    await model.deleteSelected()
    #expect(await model.gate.confirm())

    #expect(connector.calls.writes.count == 4)
    #expect(connector.calls.writeTimeLimits == [tenMinutes, tenMinutes, tenMinutes, tenMinutes])
}

@Test(
    "an editor that reads the whole document first, or reloads after a conflict, keeps the time limit", .spec("EDT-03"))
func reloadedEditorsKeepTheTimeLimit() async throws {
    let (model, connector) = try await documentsModel()
    // A projected row is read whole before editing, under the same limit.
    model.draft = QueryDraft(projection: "{ status: 1 }")
    await model.run()
    model.edit(row: 0)
    let editor = try #require(model.editor)
    await editor.loadIfNeeded()
    #expect(connector.calls.finds.last?.maxTimeMS == tenMinutes)

    // Someone else changes it: the editor reloaded from the server's version saves under the limit too.
    let id = try #require(editor.document.document["_id"])
    let other = try await connector.connect(to: ConnectionProfile(name: "y", uri: "mongodb://h"))
    _ = try await other.update(["_id": id], with: ["$set": ["status": "theirs"]], in: ns, multi: false)
    try editor.document.setText("mine", for: try field("status", in: editor))
    #expect(!(await editor.save()))
    let fresh = try #require(editor.reloadFromServer())
    try fresh.document.setText("again", for: try field("status", in: fresh))
    #expect(await fresh.save())
    #expect(connector.calls.writeTimeLimits.suffix(2) == [tenMinutes, tenMinutes])
}

@Test("index drops and hides run under the index view's time limit; builds run without one", .spec("IDX-02"))
func indexChangesCarryTheTimeLimit() async throws {
    let connector = ScriptedDatabaseConnector()
    let client = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let model = IndexesModel(namespace: ns, client: client, maxTimeMS: tenMinutes)
    model.beginCreate(IndexDraft(keys: [IndexDraft.Key(field: "status", kind: .ascending)], name: "by_status"))
    #expect(await model.createIndex())
    let index = try #require(model.indexes.value?.first { $0.name == "by_status" })
    await model.setHidden(true, for: index)
    #expect(await model.gate.confirm())
    await model.drop(index)
    #expect(await model.gate.confirm())
    #expect(connector.calls.indexWrites.count == 3)
    // A build takes as long as it takes: a limit would fail it however far it got (QA review R4).
    #expect(connector.calls.indexWriteTimeLimits == [0, tenMinutes, tenMinutes])
}

@Test("explains run under the time limit of the view that asked", .spec("EXP-01"))
func explainsCarryTheTimeLimit() async throws {
    let (model, connector) = try await documentsModel()
    await model.explainApplied()
    #expect(connector.calls.explainTimeLimits == [tenMinutes])

    let aggregation = AggregationModel(
        namespace: ns, client: try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h")),
        maxTimeMS: 90_000, clock: TestClock())
    #expect(aggregation.open(pipelineText: "[{ $match: { status: 'paid' } }]"))
    await aggregation.explainPipeline()
    #expect(connector.calls.explainTimeLimits == [tenMinutes, 90_000])

    // Without a view's setting, the default limit applies.
    let plain = ExplainModel(
        namespace: ns, client: try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h")))
    await plain.explain(.find(FindQuery()))
    #expect(connector.calls.explainTimeLimits.last == FindQuery.defaultMaxTimeMS)
}

@Test("the workspace gives every view the Settings time limit for its writes and explains", .spec("EDT-03", "IDX-02"))
func workspaceViewsUseTheSetting() async throws {
    let profile = ConnectionProfile(name: "x", uri: "mongodb://h")
    let connector = ScriptedDatabaseConnector()
    let workspace = WorkspaceModel(connections: [profile], connector: connector)
    workspace.queryDefaults = { QueryDefaults(timeLimitSeconds: 600) }
    workspace.selection = .collection(profile.id, database: "qa_shop", name: "orders")
    await workspace.connect(profile.id)
    let tab = try #require(workspace.activeTab)

    let indexes = try #require(workspace.indexes(for: tab))
    indexes.beginCreate(IndexDraft(keys: [IndexDraft.Key(field: "status", kind: .ascending)]))
    #expect(await indexes.createIndex())
    #expect(connector.calls.indexWriteTimeLimits == [IndexesModel.indexBuildTimeLimit])

    let aggregation = try #require(workspace.aggregation(for: tab))
    #expect(aggregation.open(pipelineText: "[{ $match: { status: 'paid' } }]"))
    await aggregation.explainPipeline()
    let documents = try #require(workspace.documents(for: tab))
    await documents.run()
    await documents.explainApplied()
    #expect(connector.calls.explainTimeLimits == [tenMinutes, tenMinutes])
}
