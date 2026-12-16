import BSONCore
import BisonDomain
import BisonDriver
import BisonFeatures
import BisonTestSupport
import Foundation
import SuiteCore
import SuiteTestSupport
import Testing

private let ns = MongoNamespace(database: "qa_shop", collection: "orders")

private func makeModel(connection: ConnectionSafetyFlags = ConnectionSafetyFlags())
    async throws -> (DocumentsModel, ScriptedDatabaseConnector)
{
    let connector = ScriptedDatabaseConnector()
    let client = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let model = DocumentsModel(namespace: ns, client: client, connection: connection, clock: TestClock())
    await model.run()
    return (model, connector)
}

// MARK: - Write gate

@Test(
    "the write gate runs allowed writes, holds confirmations, requires typing, and refuses denials",
    .spec("EDT-05", "CONN-17"))
func writeGate() async {
    let gate = WriteGate(connection: ConnectionSafetyFlags())
    var runs = 0
    #expect(await gate.request(.insert(ns, documents: [["a": 1]])) { runs += 1 })
    #expect(runs == 1)

    #expect(!(await gate.request(.delete(ns, filter: ["_id": 1], multi: false)) { runs += 1 }))
    #expect(gate.pending != nil && gate.pending?.requiredTyping == nil)
    #expect(await gate.confirm())
    #expect(runs == 2 && gate.pending == nil)
    #expect(!(await gate.confirm()))  // nothing pending

    let production = WriteGate(connection: ConnectionSafetyFlags(environment: .production))
    await production.request(.delete(ns, filter: ["status": "x"], multi: true), affectedCount: 5) { runs += 1 }
    #expect(production.pending?.requiredTyping == "orders")
    #expect(!(await production.confirm(typed: "order")))
    #expect(await production.confirm(typed: "orders"))
    #expect(runs == 3)
    await production.request(.delete(ns, filter: ["_id": 1], multi: false)) { runs += 1 }
    production.cancel()
    #expect(production.pending == nil && runs == 3)

    let readOnly = WriteGate(connection: ConnectionSafetyFlags(isReadOnly: true))
    await readOnly.request(.insert(ns, documents: [["a": 1]])) { runs += 1 }
    #expect(readOnly.problem?.title == "Tallhorn won't run this" && runs == 3)

    await gate.request(.insert(ns, documents: [["a": 1]])) { throw Problem(title: "Duplicate key", message: "") }
    #expect(gate.problem?.title == "Duplicate key" && !gate.isWriting)
}

@Test("read-only connections refuse every write at the client too", .spec("CONN-17"))
func readOnlyClient() async throws {
    let base = try await InMemoryDatabaseConnector().connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let client = ReadOnlyDatabaseClient(base)
    #expect(try await client.listDatabases().count == 3)
    #expect(try await client.listCollections(in: "qa_shop").count == 4)
    #expect(try await client.find(FindQuery(limit: 1), in: ns).documents.count == 1)
    #expect(try await client.estimatedCount(of: ns) == 240)
    #expect(try await client.count(["status": "paid"], in: ns, maxTimeMS: 1) == 48)
    #expect(try await client.sample(2, in: ns).count == 2)
    await #expect(throws: Problem.self) { _ = try await client.insert([[:]], into: ns) }
    await #expect(throws: Problem.self) { _ = try await client.update([:], with: [:], in: ns, multi: true) }
    await #expect(throws: Problem.self) { _ = try await client.replace([:], with: [:], in: ns) }
    await #expect(throws: Problem.self) { _ = try await client.delete([:], in: ns, multi: true) }
    await client.close()
}

@Test("the workspace hands read-only connections a refusing client", .spec("CONN-17"))
func workspaceReadOnly() async throws {
    let profile = ConnectionProfile(name: "RO", uri: "mongodb://h", isReadOnly: true)
    let workspace = WorkspaceModel(connections: [profile], connector: ScriptedDatabaseConnector())
    await workspace.connect(profile.id)
    workspace.selection = .collection(profile.id, database: "qa_shop", name: "orders")
    let documents = try #require(workspace.activeTab.flatMap { workspace.documents(for: $0) })
    await documents.run()
    documents.selection = [0]
    await documents.deleteSelected()
    #expect(documents.gate.problem != nil)  // the policy refuses before anything is sent
    #expect(documents.lastPage?.documents.count == 50)
}

// MARK: - In-memory writes

@Test("the in-memory engine inserts, updates, replaces and deletes")
func inMemoryWrites() async throws {
    let client = try await InMemoryDatabaseConnector().connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let people = MongoNamespace(database: "qa_shop", collection: "people")
    let ids = try await client.insert([["name": "Ann"], ["_id": 7, "name": "Bob"]], into: people)
    #expect(ids.count == 2 && ids[1] == .int32(7))
    #expect(
        try await client.update(["_id": 7], with: ["$set": ["name": "Rob", "age": 3]], in: people, multi: false)
            == WriteResult(matched: 1, modified: 1))
    #expect(
        try await client.update(["_id": 7], with: ["$set": ["name": "Rob"]], in: people, multi: false)
            == WriteResult(matched: 1, modified: 0))
    #expect(try await client.update(["_id": 7], with: ["$unset": ["age": ""]], in: people, multi: false).modified == 1)
    #expect(try await client.update([:], with: ["$set": ["x": 1]], in: people, multi: true).modified == 2)
    #expect(try await client.replace(["_id": 7], with: ["_id": 99, "name": "Zed"], in: people).modified == 1)
    let zed = try await client.find(FindQuery(filter: ["name": "Zed"]), in: people).documents.first
    #expect(zed?["_id"] == .int32(7) && zed?.keys == ["_id", "name"])  // _id is kept
    #expect(try await client.replace(["_id": 1234], with: [:], in: people).matched == 0)
    #expect(try await client.delete(["name": "nobody"], in: people, multi: false) == 0)
    #expect(try await client.delete([:], in: people, multi: false) == 1)
    #expect(try await client.estimatedCount(of: people) == 1)
    #expect(try await client.delete([:], in: people, multi: true) == 1)
}

// MARK: - Documents view editing

@Test("deleting selected documents asks first, then deletes by _id", .spec("EDT-05"))
func deleteSelected() async throws {
    let (model, connector) = try await makeModel()
    model.selection = [0, 1]
    await model.deleteSelected()
    let pending = try #require(model.gate.pending)
    #expect(pending.summary.affectedCount == 2)
    #expect(connector.documents(in: ns).count == 240)
    await model.gate.confirm()
    #expect(connector.documents(in: ns).count == 238)
    #expect(model.selection.isEmpty)
    model.selection = []
    await model.deleteSelected()  // nothing selected: no-op
    #expect(model.gate.pending == nil)
    model.selection = [0]
    await model.deleteSelected()
    await model.gate.confirm()
    #expect(connector.documents(in: ns).count == 237)
}

@Test("inline cell edits keep the type, guard the old value and reload", .spec("EDT-04"))
func inlineEdit() async throws {
    let (model, connector) = try await makeModel()
    let first = try #require(model.document(at: 0))
    let row = try #require(DocumentsModel.rowID(of: first))
    #expect(await model.updateCell(rowID: row, key: "status", text: "archived"))
    let stored = connector.documents(in: ns).first { $0["_id"] == first["_id"] }
    #expect(stored?["status"] == .string("archived"))
    guard case .update(let filter, let update)? = connector.calls.writes.last else {
        Issue.record("expected an update")
        return
    }
    #expect(filter["status"] == .string("new"))  // conflict guard
    #expect(update[path: "$set.status"] == .string("archived"))

    #expect(await model.updateCell(rowID: row, key: "total", text: "12.50"))
    let total = connector.documents(in: ns).first { $0["_id"] == first["_id"] }?["total"]
    #expect(total == .decimal128(Decimal128("12.50")!))  // still Decimal128, trailing zero kept

    #expect(!(await model.updateCell(rowID: row, key: "createdAt", text: "not a date")))
    #expect(model.gate.problem != nil)
    #expect(await model.updateCell(rowID: row, key: "status", text: "archived"))  // unchanged: nothing written
    #expect(!(await model.updateCell(rowID: row, key: "items", text: "x")))  // arrays need the editor
    #expect(!(await model.updateCell(rowID: "objectId:00", key: "status", text: "x")))  // not on this page
    #expect(!(await model.updateCell(rowID: row, key: "missing", text: "x")))
}

@Test(
    "inline edits of names with a dot, a leading $ or no name change that field by name, never a nested path",
    .spec("EDT-03", "EDT-04"))
func inlineEditUnaddressableNames() async throws {
    // QA F-M7-1: editing the top-level "with.dot" wrote `$set: { "with.dot": … }`, which changed `with.dot` (nested).
    let original = try BSONDocument([
        ("_id", 1), ("with.dot", "A"), ("with", .document(["dot": "A"])), ("$price", 5), ("", "empty"),
    ])
    let connector = ScriptedDatabaseConnector(documents: [ns: [original]])
    let client = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let model = DocumentsModel(namespace: ns, client: client, connection: ConnectionSafetyFlags(), clock: TestClock())
    await model.run()
    let row = try #require(DocumentsModel.rowID(of: original))

    #expect(await model.updateCell(rowID: row, key: "with.dot", text: "B"))
    #expect(await model.updateCell(rowID: row, key: "$price", text: "6"))
    #expect(await model.updateCell(rowID: row, key: "", text: "filled"))
    let expected = try BSONDocument([
        ("_id", 1), ("with.dot", "B"), ("with", .document(["dot": "A"])), ("$price", 6), ("", "filled"),
    ])
    #expect(connector.documents(in: ns) == [expected])
    guard case .pipelineUpdate(let filter, let pipeline)? = connector.calls.writes.first else {
        Issue.record("expected a pipeline update, got \(connector.calls.writes)")
        return
    }
    #expect(filter.keys == ["_id", "$expr"])  // guarded by name, not by a path
    #expect(pipeline.count == 1)
    #expect(connector.calls.writes.allSatisfy { if case .pipelineUpdate = $0 { true } else { false } })
}

@Test("an inline edit by name reports a concurrent change of that field", .spec("EDT-03", "EDT-04"))
func inlineEditByNameConflict() async throws {
    let original = try BSONDocument([("_id", 1), ("a.b", "A")])
    let connector = ScriptedDatabaseConnector(documents: [ns: [original]])
    let client = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let model = DocumentsModel(namespace: ns, client: client, connection: ConnectionSafetyFlags(), clock: TestClock())
    await model.run()
    connector.setDocuments([ns: [try BSONDocument([("_id", 1), ("a.b", "changed")])]])
    #expect(!(await model.updateCell(rowID: try #require(DocumentsModel.rowID(of: original)), key: "a.b", text: "B")))
    #expect(model.gate.problem?.title == "The document changed on the server")
    #expect(connector.documents(in: ns).first?["a.b"] == .string("changed"))
}

@Test("an inline edit never replaces a document, so one with two fields of the same name is refused", .spec("EDT-04"))
func inlineEditDuplicateNames() async throws {
    let original = try BSONDocument([("_id", 1), ("a", 1), ("a", 2)])
    let connector = ScriptedDatabaseConnector(documents: [ns: [original]])
    let client = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let model = DocumentsModel(namespace: ns, client: client, connection: ConnectionSafetyFlags(), clock: TestClock())
    await model.run()
    #expect(!(await model.updateCell(rowID: try #require(DocumentsModel.rowID(of: original)), key: "a", text: "3")))
    #expect(model.gate.problem?.title == "Can't change “a” here")
    #expect(connector.calls.writes.isEmpty)
    #expect(connector.documents(in: ns) == [original])
}

@Test("an inline edit that lost a race reports the conflict", .spec("EDT-03", "EDT-04"))
func inlineConflict() async throws {
    let (model, connector) = try await makeModel()
    let first = try #require(model.document(at: 0))
    let id = try #require(first["_id"])
    let other = try await connector.connect(to: ConnectionProfile(name: "y", uri: "mongodb://h"))
    _ = try await other.update(["_id": id], with: ["$set": ["status": "changed"]], in: ns, multi: false)
    #expect(
        !(await model.updateCell(rowID: try #require(DocumentsModel.rowID(of: first)), key: "status", text: "mine")))
    #expect(model.gate.problem?.title == "The document changed on the server")
}

// MARK: - Document editor

@Test("the editor saves only changed paths, guarded, and reloads", .spec("EDT-01", "EDT-03"))
func editorSave() async throws {
    let (model, connector) = try await makeModel()
    model.edit(row: 0)
    let editor = try #require(model.editor)
    #expect(editor.title.hasPrefix("Edit ObjectId("))
    #expect(!editor.hasChanges)
    #expect(await editor.save())  // nothing changed: nothing written
    let status = try #require(editor.document.children(of: nil).first { editor.document[$0]?.key == "status" })
    try editor.document.setText("paid", for: status)
    guard case .success(let update?) = editor.pendingUpdate() else {
        Issue.record("expected a diff")
        return
    }
    #expect(update.changes.map(\.path) == ["status"])
    #expect(editor.hasChanges)
    #expect(await editor.save())
    #expect(editor.didSave)
    #expect(model.editor == nil)  // closed after saving
    guard case .update(let filter, _)? = connector.calls.writes.last else {
        Issue.record("expected an update")
        return
    }
    #expect(filter["status"] == .string("new"))
}

@Test(
    "the editor saves documents with $-prefixed and empty names: by name, or as a pipeline replacement",
    .spec("EDT-01", "EDT-03"))
func editorSavesUnaddressableNames() async throws {
    // QA F-M7-2: the empty name blocked saving, and a replacement with "$price" was refused before it was sent.
    let original = try BSONDocument([("_id", 1), ("", "e"), ("$price", 5), ("a", 1)])
    let connector = ScriptedDatabaseConnector(documents: [ns: [original]])
    let client = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let model = DocumentsModel(namespace: ns, client: client, connection: ConnectionSafetyFlags(), clock: TestClock())
    await model.run()

    model.edit(row: 0)
    var editor = try #require(model.editor)
    #expect(editor.document.isValid)  // the loaded empty name isn't an error
    let price = try #require(editor.document.children(of: nil).first { editor.document[$0]?.key == "$price" })
    try editor.document.setText("6", for: price)
    #expect(await editor.save())
    #expect(connector.documents(in: ns) == [try BSONDocument([("_id", 1), ("", "e"), ("$price", 6), ("a", 1)])])
    guard case .pipelineUpdate? = connector.calls.writes.last else {
        Issue.record("expected a pipeline update, got \(connector.calls.writes)")
        return
    }

    // Moving "a" before "$price" needs a replacement, which a replacement document can't carry: a pipeline does.
    await model.reload()
    model.edit(row: 0)
    editor = try #require(model.editor)
    let a = try #require(editor.document.children(of: nil).first { editor.document[$0]?.key == "a" })
    #expect(try editor.document.moveUp(a))
    guard case .success(let update?) = editor.pendingUpdate() else {
        Issue.record("expected a diff")
        return
    }
    #expect(update.requiresReplace)
    #expect(await editor.save())
    #expect(connector.documents(in: ns) == [try BSONDocument([("_id", 1), ("", "e"), ("a", 1), ("$price", 6)])])
    guard case .pipelineUpdate(_, let stages)? = connector.calls.writes.last else {
        Issue.record("expected a pipeline replacement, got \(connector.calls.writes)")
        return
    }
    #expect(stages.first?.keys == ["$replaceWith"])
}

@Test("raw EJSON mode round-trips, validates and protects _id", .spec("EDT-02"))
func rawMode() async throws {
    let (model, _) = try await makeModel()
    model.edit(row: 0)
    let editor = try #require(model.editor)
    #expect(editor.setRawMode(true))
    #expect(editor.isRawMode && editor.rawText.contains("\"$oid\""))
    #expect(editor.setRawMode(true))  // already raw
    editor.rawText = "{ not json"
    #expect(!editor.setRawMode(false))
    #expect(editor.rawError != nil && editor.isRawMode)
    guard case .failure = editor.currentDocument() else {
        Issue.record("invalid raw text must not save")
        return
    }
    await editor.save()
    #expect(editor.gate.problem != nil)
    editor.rawText = #"{"_id": 1, "status": "x"}"#
    #expect(!editor.setRawMode(false))  // a different _id
    let original = try #require(model.document(at: 0))
    var edited = original.map { ($0.key, $0.value) }
    edited.append(("note", .string("hi")))
    editor.rawText = EJSONText.string(try BSONDocument(edited))
    guard case .success(let update?) = editor.pendingUpdate() else {
        Issue.record("expected a diff from raw text")
        return
    }
    #expect(update.changes.map(\.path) == ["note"])
    #expect(editor.setRawMode(false) && !editor.isRawMode)
}

@Test("saving detects a concurrent change or deletion and can reload the server's version", .spec("EDT-03"))
func editorConflict() async throws {
    let (model, connector) = try await makeModel()
    model.edit(row: 0)
    let editor = try #require(model.editor)
    let id = try #require(model.document(at: 0)?["_id"])
    let status = try #require(editor.document.children(of: nil).first { editor.document[$0]?.key == "status" })
    try editor.document.setText("mine", for: status)
    let other = try await connector.connect(to: ConnectionProfile(name: "y", uri: "mongodb://h"))
    _ = try await other.update(["_id": id], with: ["$set": ["status": "theirs"]], in: ns, multi: false)
    #expect(!(await editor.save()))
    guard case .changed(let current)? = editor.conflict else {
        Issue.record("expected a conflict")
        return
    }
    #expect(current["status"] == .string("theirs"))
    let fresh = try #require(editor.reloadFromServer())
    #expect(!fresh.hasChanges)

    _ = try await other.delete(["_id": id], in: ns, multi: false)
    try fresh.document.setText(
        "again", for: try #require(fresh.document.children(of: nil).first { fresh.document[$0]?.key == "status" }))
    #expect(!(await fresh.save()))
    #expect(fresh.conflict == .deleted)
    #expect(fresh.reloadFromServer() == nil)

    editor.usesConflictGuard = false  // without the guard the save goes through by _id
    _ = try await other.insert([current], into: ns)
    #expect(await editor.save())
}

@Test("insert: blank, from the schema template, and duplicate without _id", .spec("EDT-05"))
func insertAndDuplicate() async throws {
    let (model, connector) = try await makeModel()
    model.insertDocument()
    var editor = try #require(model.editor)
    #expect(editor.isInsert && editor.title == "New Document" && editor.hasChanges)
    try editor.document.addField(named: "note", value: "hello")
    #expect(await editor.save())
    #expect(connector.documents(in: ns).count == 241)

    await model.loadSchemaIfNeeded()
    model.insertDocument(fromTemplate: true)
    editor = try #require(model.editor)
    #expect(editor.document.document.keys.contains("status"))
    #expect(!editor.document.document.keys.contains("_id"))

    model.duplicate(row: 0)
    editor = try #require(model.editor)
    // The save above reloads the page; rows shown while it loads are read whole first (a no-op otherwise).
    await editor.loadIfNeeded()
    #expect(!editor.document.document.keys.contains("_id") && editor.document.document.keys.contains("userEmail"))
    #expect(await editor.save())
    #expect(connector.documents(in: ns).count == 242)
    model.duplicate(row: 999)
    model.edit(row: 999)
}

@Test("an invalid value blocks saving; diff errors are reported", .spec("EDT-01"))
func invalidEditor() async throws {
    let (model, _) = try await makeModel()
    model.edit(row: 0)
    let editor = try #require(model.editor)
    let created = try #require(editor.document.children(of: nil).first { editor.document[$0]?.key == "createdAt" })
    #expect(throws: EditError.self) { try editor.document.setText("nope", for: created) }
    #expect(!(await editor.save()))
    #expect(editor.gate.problem?.title == "Some values aren't valid")
}

@Test("documents and aggregation hand out explain and export for the current query", .spec("EXP-01", "IO-01"))
func analysisFactories() async throws {
    let (model, connector) = try await makeModel()
    #expect(model.makeExport().options.source == .collection)
    model.draft = QueryDraft(filter: "{status: 'paid'}", limit: "10")
    await model.run()
    guard case .query(let query) = model.makeExport().options.source else {
        Issue.record("expected a query export")
        return
    }
    #expect(query.filter["status"] == .string("paid") && query.limit == 10)
    let explain = model.makeExplain()
    await explain.explain(model.applied)
    #expect(explain.summary.value != nil)
    #expect(model.presentedExplain == nil)
    await model.explainApplied()  // the status bar's Explain button
    #expect(model.presentedExplain?.summary.value != nil)
    #expect(connector.calls.explains.last == .find(FindQuery(filter: ["status": "paid"], limit: 10)))

    let aggregationConnector = ScriptedDatabaseConnector()
    let client = try await aggregationConnector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let aggregation = AggregationModel(namespace: ns, client: client, clock: TestClock())
    #expect(aggregation.open(pipelineText: "[{ $match: { status: 'paid' } }]"))
    #expect(aggregation.compiledPipeline?.count == 1)
    #expect(aggregation.makeExplain() != nil && aggregation.makeExport() != nil)
    await aggregation.explainPipeline(allowDiskUse: true)  // the toolbar's Explain button
    #expect(aggregation.presentedExplain?.summary.value != nil)
    #expect(
        aggregationConnector.calls.explains.last == .aggregate(aggregation.compiledPipeline ?? [], allowDiskUse: true))
    #expect(aggregation.open(pipelineText: "[{ $out: 'x' }]"))
    #expect(aggregation.makeExport() == nil)  // pipelines that write can't be exported
    _ = aggregation.open(pipelineText: "[{ $match: { status: } }]")
    #expect(aggregation.compiledPipeline == nil && aggregation.makeExplain() == nil)
    aggregation.presentedExplain = nil
    await aggregation.explainPipeline()  // nothing to explain
    #expect(aggregation.presentedExplain == nil)
}

@Test("the workspace caches aggregation and index models per tab and restores pipelines", .spec("AGG-07", "IDX-01"))
func workspaceAnalysisModels() async throws {
    let profile = ConnectionProfile(name: "x", uri: "mongodb://h")
    let store = InMemoryWorkspaceStateStore()
    let workspace = WorkspaceModel(connections: [profile], connector: ScriptedDatabaseConnector(), stateStore: store)
    workspace.selection = .collection(profile.id, database: "qa_shop", name: "orders")
    var tab = try #require(workspace.activeTab)
    #expect(workspace.aggregation(for: tab) == nil && workspace.indexes(for: tab) == nil)  // not connected yet
    await workspace.connect(profile.id)
    let aggregation = try #require(workspace.aggregation(for: tab))
    #expect(workspace.aggregation(for: tab) === aggregation)
    #expect(workspace.indexes(for: tab) === workspace.indexes(for: tab))
    #expect(aggregation.open(pipelineText: "[{ $match: { status: 'paid' } }]"))
    await aggregation.runFull()
    tab = try #require(workspace.activeTab)
    #expect(tab.pipelineText.contains("$match"))

    let relaunched = WorkspaceModel(connections: [profile], connector: ScriptedDatabaseConnector(), stateStore: store)
    await relaunched.connect(profile.id)
    let restored = try #require(relaunched.activeTab.flatMap { relaunched.aggregation(for: $0) })
    #expect(restored.draft.stages.first?.operator == "$match")
    relaunched.closeTab(try #require(relaunched.activeTab).id)
}

@Test("changing a field's type converts exactly, or starts from an empty value of the new type", .spec("EDT-01"))
func editorChangesType() async throws {
    let (model, _) = try await makeModel()
    model.edit(row: 0)
    let editor = try #require(model.editor)
    let status = try #require(editor.document.children(of: nil).first { editor.document[$0]?.key == "status" })
    let original = try #require(editor.document[status]?.value)
    #expect(original.typeName == "string")

    editor.changeType(of: status, to: .int32)  // "paid" isn't a number: reset to 0
    #expect(editor.document[status]?.value == .int32(0))
    editor.changeType(of: status, to: .int64)  // exact
    #expect(editor.document[status]?.value == .int64(0))
}

@Test("a save writing whole fields by name is always guarded, even with conflict detection off", .spec("EDT-03"))
func fieldWritesAlwaysGuarded() async throws {
    // QA review D7: a field write replaces whole top-level fields; unguarded, it reverted others' changes inside them.
    let (model, connector) = try await makeModel()
    model.edit(row: 0)
    let editor = try #require(model.editor)
    let id = try #require(model.document(at: 0)?["_id"])
    editor.usesConflictGuard = false
    try editor.document.addField(named: "zip", value: "10115")
    try editor.document.addField(named: "city", value: "Berlin")  // not MongoDB's append order: written by name
    guard case .success(let update?) = editor.pendingUpdate() else {
        Issue.record("expected an update")
        return
    }
    #expect(update.writesFields)
    let other = try await connector.connect(to: ConnectionProfile(name: "y", uri: "mongodb://h"))
    _ = try await other.update(["_id": id], with: ["$set": ["zip": "99999"]], in: ns, multi: false)
    #expect(!(await editor.save()))
    #expect(editor.conflict != nil)
    #expect(connector.documents(in: ns).first { $0["_id"] == id }?["zip"] == .string("99999"))
}
