import BSONCore
import BisonDomain
import BisonFeatures
import BisonTestSupport
import Foundation
import SuiteCore
import SuiteTestSupport
import Testing

/// Writes from the documents grid reach exactly the document the user chose: rows are found by their document's own
/// `_id`, never by position, and rows whose `_id` a projection computed or left out can't be changed at all.
private let ns = MongoNamespace(database: "qa_shop", collection: "people")

@MainActor
private func makeModel(
    _ documents: [BSONDocument], projection: String = "", isView: Bool = false
) async throws -> (DocumentsModel, ScriptedDatabaseConnector) {
    let connector = ScriptedDatabaseConnector(
        catalog: ["qa_shop": [CollectionInfo(name: "people")]], documents: [ns: documents])
    let client = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let model = DocumentsModel(
        namespace: ns, client: client, draft: QueryDraft(projection: projection), isView: isView, clock: TestClock())
    await model.run()
    return (model, connector)
}

private let linked: [BSONDocument] = [["_id": 1, "ref": 2, "name": "one"], ["_id": 2, "name": "two"]]

@MainActor
@Test(
    "a projection that computes _id makes rows unidentified: nothing deletes, edits or duplicates another document",
    .spec("EDT-01", "EDT-04", "EDT-05"), .timeLimit(.minutes(3)))
func computedIDRowsChangeNothing() async throws {
    let (model, connector) = try await makeModel(linked, projection: "{ _id: '$ref', name: 1 }")
    let row = try #require(model.document(at: 0))
    #expect(row["_id"] == 2, "the row shows document 1 under document 2's _id")
    #expect(!model.rowsHaveStoredIDs)

    model.selection = [0]
    await model.deleteSelected()
    #expect(model.gate.pending == nil)
    #expect(model.gate.problem?.title == "Can't open this document")
    #expect(model.gate.problem?.message.contains("changes _id") == true)

    model.gate.problem = nil
    await model.delete(rowIDs: [DocumentsModel.rowID(of: row)])
    #expect(model.gate.pending == nil && model.gate.problem != nil)

    model.edit(row: 0)
    #expect(model.editor == nil)
    model.duplicate(row: 0)
    #expect(model.editor == nil)
    let rowID = try #require(DocumentsModel.rowID(of: row))
    #expect(!(await model.updateCell(rowID: rowID, key: "name", text: "changed")))

    #expect(connector.calls.writes.isEmpty)
    #expect(connector.documents(in: ns) == linked)
}

@MainActor
@Test(
    "projections that keep _id as stored leave rows editable and deletable", .spec("EDT-05"), .timeLimit(.minutes(3)))
func storedIDProjectionsStayIdentified() async throws {
    for projection in ["{ name: 1 }", "{ _id: 1, name: 1 }", "{ ref: 0 }"] {
        let (model, _) = try await makeModel(linked, projection: projection)
        #expect(model.rowsHaveStoredIDs, "\(projection)")
        model.selection = [0]
        await model.deleteSelected()
        #expect(model.gate.pending?.summary.affectedCount == 1, "\(projection)")
        model.gate.cancel()
    }
    let (partial, _) = try await makeModel([["_id": ["a": 1, "b": 2], "n": 1]], projection: "{ '_id.a': 1 }")
    #expect(!partial.rowsHaveStoredIDs, "part of a compound _id names no document")
}

@MainActor
@Test(
    "deleting by row identity removes the chosen documents wherever a reload moved them", .spec("EDT-05", "DOC-04"),
    .timeLimit(.minutes(3)))
func deleteFollowsTheDocumentNotTheRow() async throws {
    let documents: [BSONDocument] = [["_id": 1, "n": "a"], ["_id": 2, "n": "b"], ["_id": 3, "n": "c"]]
    let (model, connector) = try await makeModel(documents)
    let chosen = try #require(model.document(at: 1))
    let rowID = DocumentsModel.rowID(of: chosen)

    // Someone else deletes the first document; after the reload, the chosen one is the first row.
    let client = try await connector.connect(to: ConnectionProfile(name: "y", uri: "mongodb://h"))
    _ = try await client.delete(["_id": 1], in: ns, multi: false)
    await model.reload()
    #expect(model.document(at: 1)?["_id"] == 3)

    await model.delete(rowIDs: [rowID])
    let pending = try #require(model.gate.pending)
    #expect(pending.summary.affectedCount == 1)
    await model.gate.confirm()
    #expect(connector.documents(in: ns) == [["_id": 3, "n": "c"]])
}

@MainActor
@Test(
    "a row whose document left the page is refused instead of acting on its replacement", .spec("DOC-01", "EDT-05"),
    .timeLimit(.minutes(3)))
func vanishedRowsAreRefused() async throws {
    let documents: [BSONDocument] = [["_id": 1], ["_id": 2]]
    let (model, connector) = try await makeModel(documents)
    let goneDocument = try #require(model.document(at: 0))
    let gone = DocumentsModel.rowID(of: goneDocument)
    let client = try await connector.connect(to: ConnectionProfile(name: "y", uri: "mongodb://h"))
    _ = try await client.delete(["_id": 1], in: ns, multi: false)
    await model.reload()

    let remaining = try #require(model.document(at: 0))
    await model.delete(rowIDs: [gone, DocumentsModel.rowID(of: remaining)])
    #expect(model.gate.pending == nil, "not even the row still there: the count shown must be what was chosen")
    #expect(model.gate.problem?.title == "The results changed")
    model.edit(rowID: gone)
    #expect(model.editor == nil)
    model.duplicate(rowID: gone)
    #expect(model.editor == nil)
    await model.delete(rowIDs: [nil])
    #expect(model.gate.pending == nil)
    #expect(connector.calls.writes.count == 1, "only the other client's delete")
}

@MainActor
@Test(
    "an inline edit made on a page the model has since replaced writes nothing", .spec("EDT-04", "DOC-01"),
    .timeLimit(.minutes(3)))
func inlineEditOnAStalePageIsRefused() async throws {
    let (model, connector) = try await makeModel([["_id": 1, "n": "a"]])
    let first = try #require(model.document(at: 0))
    let rowID = try #require(DocumentsModel.rowID(of: first))
    let shown = model.revision
    await model.reload()
    #expect(!(await model.updateCell(rowID: rowID, key: "n", text: "b", shownRevision: shown)))
    #expect(model.gate.problem?.title == "The results changed")
    #expect(connector.calls.writes.isEmpty)
    #expect(await model.updateCell(rowID: rowID, key: "n", text: "b", shownRevision: model.revision))
    #expect(connector.documents(in: ns) == [["_id": 1, "n": "b"]])
}

@MainActor
@Test(
    "an inline edit of binary data keeps its subtype", .spec("EDT-04"), .timeLimit(.minutes(3)),
    arguments: [UInt8(3), 0x80, 0x05])
func inlineBinaryEditKeepsItsSubtype(_ subtype: UInt8) async throws {
    let original = BSONValue.binary(BSONBinary(subtype: subtype, data: Array(repeating: 1, count: 16)))
    let (model, connector) = try await makeModel([["_id": 1, "b": original]])
    let first = try #require(model.document(at: 0))
    let rowID = try #require(DocumentsModel.rowID(of: first))
    let edited = BSONValue.binary(BSONBinary(subtype: subtype, data: Array(repeating: 2, count: 16)))
    let text = EditableValue.editText(for: edited, timeZone: .current)
    #expect(await model.updateCell(rowID: rowID, key: "b", text: text))
    #expect(connector.documents(in: ns).first?["b"] == edited)
}

@MainActor
@Test("a view's documents open locked however they're opened", .spec("EDT-05"), .timeLimit(.minutes(3)))
func viewRowsOpenLocked() async throws {
    let (model, _) = try await makeModel([["_id": 1, "n": "a"]], isView: true)
    model.edit(row: 0)
    #expect(model.editor?.isLocked == true)
    model.editor = nil
    let first = try #require(model.document(at: 0))
    model.edit(rowID: DocumentsModel.rowID(of: first))
    #expect(model.editor?.isLocked == true)
}

@Test(
    "only a projection that leaves _id as stored returns each document's own _id", .spec("EDT-01"),
    arguments: [
        (nil, true), ("{}", true), ("{ a: 1 }", true), ("{ a: 0 }", true), ("{ _id: 1 }", true),
        ("{ _id: true }", true), ("{ _id: 2.5 }", true), ("{ _id: 0 }", false), ("{ _id: false }", false),
        ("{ _id: '$ref' }", false), ("{ _id: { $literal: 7 } }", false), ("{ _id: 'x' }", false),
        ("{ '_id.a': 1 }", false), ("{ '_id.a': 0, b: 1 }", false), ("{ _id: { $toString: '$_id' } }", false),
    ] as [(String?, Bool)])
func projectionIdentity(_ projection: String?, _ keeps: Bool) throws {
    let document = try projection.map { try ShellParser().parseDocument($0) }
    #expect(FindQuery.projectionKeepsStoredID(document) == keeps)
}

@MainActor
@Test(
    "a view's rows open as clicked even when they share an _id, and not at all once the page changed",
    .spec("EDT-05", "DOC-01"), .timeLimit(.minutes(3)))
func viewRowsOpenAsClicked() async throws {
    // `$unwind` keeps the parent's _id on every row.
    let unwound: [BSONDocument] = [["_id": 1, "item": "a"], ["_id": 1, "item": "b"], ["_id": 2, "item": "c"]]
    let (model, _) = try await makeModel(unwound, isView: true)
    let second = try #require(model.document(at: 1))
    model.edit(rowID: DocumentsModel.rowID(of: second), row: 1, shownRevision: model.revision)
    #expect(model.editor?.document.document == second, "the row clicked, not the first with its _id")
    #expect(model.editor?.isLocked == true && model.editor?.canUnlock == false)

    model.editor = nil
    model.edit(rowID: DocumentsModel.rowID(of: second), row: 1, shownRevision: model.revision - 1)
    #expect(model.editor == nil)
    #expect(model.gate.problem?.title == "The results changed")
}

@MainActor
@Test(
    "a document without an _id opens read-only and can't be unlocked, saved or deleted", .spec("EDT-05"),
    .timeLimit(.minutes(3)))
func documentsWithoutAnIDAreReadOnly() async throws {
    // A view's `$project: { _id: 0 }`, or `system.profile`: `{ _id: null }` would match every one of them.
    let profile: [BSONDocument] = [["op": "query", "millis": 3], ["op": "update", "millis": 9]]
    let (model, connector) = try await makeModel(profile)
    model.edit(rowID: nil, row: 1, shownRevision: model.revision)
    let editor = try #require(model.editor)
    #expect(editor.isLocked && !editor.canUnlock)
    editor.unlock()
    #expect(editor.isLocked)
    #expect(!(await editor.save()))

    model.selection = [0]
    await model.deleteSelected()
    #expect(model.gate.pending == nil)
    #expect(model.gate.problem?.message == "It has no _id, so Tallhorn can't find it again to change or delete it.")
    #expect(connector.calls.writes.isEmpty)
}

@MainActor
@Test("an agent's locked document can still be unlocked", .spec("MCP-15", "EDT-01"), .timeLimit(.minutes(3)))
func agentLockedDocumentsUnlock() async throws {
    let (model, _) = try await makeModel([["_id": 1, "n": "a"]])
    model.edit(row: 0, locked: true)
    let editor = try #require(model.editor)
    #expect(editor.canUnlock)
    editor.unlock()
    #expect(!editor.isLocked)
}
