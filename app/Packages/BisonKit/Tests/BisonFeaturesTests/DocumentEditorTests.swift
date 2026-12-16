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

private let person: BSONDocument = [
    "_id": 1, "name": "Ann", "email": "ann@example.com", "price": 15.0, "at": .date(1_727_526_300_123),
    "plan": "pro",
]

private func documents(
    _ stored: [BSONDocument] = [person], projection: String = "",
    connection: ConnectionSafetyFlags = ConnectionSafetyFlags(), maxTimeMS: Int32 = FindQuery.defaultMaxTimeMS
) async throws -> (DocumentsModel, ScriptedDatabaseConnector) {
    let connector = ScriptedDatabaseConnector(documents: [ns: stored])
    let client = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let model = DocumentsModel(
        namespace: ns, client: client, maxTimeMS: maxTimeMS, draft: QueryDraft(projection: projection),
        connection: connection, clock: TestClock())
    await model.run()
    return (model, connector)
}

private func node(_ editor: DocumentEditorModel, _ key: String) throws -> EditableDocument.NodeID {
    try #require(editor.document.children(of: nil).first { editor.document[$0]?.key == key })
}

private func stored(_ connector: ScriptedDatabaseConnector) -> BSONDocument? {
    connector.documents(in: ns).first
}

// MARK: - Projected rows (EDT-01…03)

@Test(
    "a row read with a projection opens on the whole document, so a replace keeps the hidden fields",
    .spec("EDT-01", "EDT-03"))
func projectedRowLoadsWholeDocument() async throws {
    let (model, connector) = try await documents(projection: "{ name: 1, email: 1 }")
    #expect(model.document(at: 0)?.keys == ["_id", "name", "email"])
    model.edit(row: 0)
    let editor = try #require(model.editor)
    #expect(editor.loading == .loading)
    #expect(!editor.hasChanges && !editor.hasUnsavedChanges)
    #expect(!(await editor.save()))  // nothing is written before the whole document is there
    #expect(connector.calls.writes.isEmpty)

    await editor.loadIfNeeded()
    #expect(editor.loading == .loaded)
    #expect(editor.document.document == person)
    #expect(connector.calls.finds.last?.filter == ["_id": ["$eq": 1]])
    await editor.loadIfNeeded()  // already loaded: no second read
    #expect(connector.calls.finds.count == 2)

    // Renaming a field that isn't last can only be saved as a replace; the replace has every field.
    editor.setPendingKey("fullName", for: try node(editor, "name"))
    #expect(await editor.save())
    #expect(stored(connector)?.keys == ["_id", "fullName", "email", "price", "at", "plan"])
    #expect(stored(connector)?["plan"] == "pro")
    guard case .replace(let filter)? = connector.calls.writes.last else {
        Issue.record("expected a replace, got \(connector.calls.writes)")
        return
    }
    // The replace is guarded by the whole document as it was read.
    #expect(filter["$expr"] != nil && filter["_id"] == 1)
}

@Test("a projected row whose document is gone says so; a failed read can be tried again", .spec("EDT-01"))
func projectedRowGoneOrFailing() async throws {
    let (model, connector) = try await documents(projection: "{ name: 1 }", maxTimeMS: 1_234)
    model.edit(row: 0)
    let gone = try #require(model.editor)
    connector.setDocuments([ns: []])
    await gone.loadIfNeeded()
    #expect(gone.loading == .gone && !gone.hasChanges)
    #expect(DocumentEditorModel.goneProblem.title == "The document no longer exists")
    #expect(DocumentEditorModel.goneProblem.recoverySuggestion != nil)
    connector.setDocuments([ns: [person]])
    await gone.loadIfNeeded()  // gone stays gone: the way on is to close the editor
    #expect(gone.loading == .gone)

    model.edit(row: 0)
    let editor = try #require(model.editor)
    connector.failFind(with: Problem(title: "Not authorized", message: "find denied"))
    await editor.loadIfNeeded()
    guard case .failed(let failed) = editor.loading else {
        Issue.record("expected the read to fail")
        return
    }
    #expect(failed.title == "Couldn't read the document")
    #expect(failed.details?.contains("Not authorized") == true)
    connector.failFind(with: nil)
    await editor.loadIfNeeded()  // Try Again
    #expect(editor.loading == .loaded && editor.document.document == person)
    #expect(connector.calls.finds.last?.maxTimeMS == 1_234)  // the user's time limit
}

@Test("closing the editor mid-read and showing it again waits for that read, never stuck", .spec("EDT-01"))
func projectedRowReadSurvivesTheSheet() async throws {
    let (model, connector) = try await documents(projection: "{ name: 1 }")
    model.edit(row: 0)
    let editor = try #require(model.editor)
    connector.holdNextFind()
    let shown = Task { await editor.loadIfNeeded() }  // the sheet's task
    try await waitWhile { !connector.isHoldingFind }
    shown.cancel()  // the sheet closed
    let shownAgain = Task { await editor.loadIfNeeded() }
    connector.releaseFind()
    await shown.value
    await shownAgain.value
    #expect(editor.loading == .loaded && editor.document.document == person)
    #expect(connector.calls.finds.count == 2)  // the page and one read
}

@Test("duplicating a projected row copies the whole document", .spec("EDT-05"))
func projectedRowDuplicates() async throws {
    let (model, connector) = try await documents(projection: "{ name: 1 }")
    model.duplicate(row: 0)
    let editor = try #require(model.editor)
    #expect(editor.isInsert && editor.loading == .loading && !editor.hasChanges)
    await editor.loadIfNeeded()
    #expect(editor.document.document.keys == ["name", "email", "price", "at", "plan"])
    #expect(await editor.save())
    #expect(connector.documents(in: ns).count == 2)
}

@Test("a projection without _id can't open the editor; it says why", .spec("EDT-01"))
func projectedRowWithoutIdentifier() async throws {
    let (model, _) = try await documents(projection: "{ _id: 0, name: 1 }")
    model.edit(row: 0)
    #expect(model.editor == nil)
    #expect(model.gate.problem?.title == "Can't open this document")
    model.gate.problem = nil
    model.duplicate(row: 0)
    #expect(model.editor == nil && model.gate.problem != nil)
    model.insertDocument()  // the next editor doesn't inherit that problem
    #expect(model.editor != nil && model.gate.problem == nil)
}

@Test("rows left on screen by a cancelled or failed run are read whole before editing", .spec("EDT-01"))
func staleRowsLoadWholeDocument() async throws {
    let (model, connector) = try await documents(projection: "{ name: 1 }")
    // A new query without a projection is cancelled: the projected rows stay on screen.
    model.draft = QueryDraft()
    connector.holdNextFind()
    let running = Task { await model.run() }
    try await waitWhile { !connector.isHoldingFind }
    model.cancel()
    await running.value
    #expect(model.wasCancelled && model.document(at: 0)?.keys == ["_id", "name"])
    model.edit(row: 0)
    #expect(model.editor?.loading == .loading)

    connector.failFind(with: Problem(title: "Down", message: ""))
    await model.run()
    model.edit(row: 0)
    #expect(model.editor?.loading == .loading)

    connector.failFind(with: nil)
    await model.run()
    model.edit(row: 0)
    #expect(model.editor?.loading == .loaded)  // a whole document from the applied query opens at once
}

// MARK: - Typing (EDT-01)

@Test("typing 20 over 15.0 saves 20.0, even when Save comes before leaving the field", .spec("EDT-01", "EDT-03"))
func typingThenSaving() async throws {
    let (model, connector) = try await documents()
    model.edit(row: 0)
    let editor = try #require(model.editor)
    let price = try node(editor, "price")
    for typed in ["", "2", "20"] {
        editor.setPendingText(typed, for: price)
        #expect(editor.document.editText(of: price, timeZone: editor.timeZone) == typed)
    }
    #expect(editor.hasChanges && editor.hasUnsavedChanges)
    #expect(await editor.save())
    #expect(stored(connector)?["price"] == 20.0)
    guard case .update(let filter, let update)? = connector.calls.writes.last else {
        Issue.record("expected an update")
        return
    }
    #expect(update == ["$set": ["price": 20.0]])
    #expect(filter == ["_id": 1, "price": 15.0])
}

@Test("a date typed character by character saves, in the editor's time zone", .spec("EDT-01", "EDT-08"))
func typingDateThenSaving() async throws {
    let (model, connector) = try await documents()
    model.edit(row: 0)
    let editor = try #require(model.editor)
    editor.setTimeZone(.gmt)
    let at = try node(editor, "at")
    let text = "2026-09-28 14:05:00.123"
    for length in 1...text.count { editor.setPendingText(String(text.prefix(length)), for: at) }
    editor.commitText(for: at)
    #expect(editor.document.editText(of: at, timeZone: editor.timeZone) == "2026-09-28T14:05:00.123Z")
    #expect(await editor.save())
    #expect(stored(connector)?["at"] == .date(1_790_604_300_123))
}

@Test("an invalid typed value isn't saved; its error stays on the field", .spec("EDT-01"))
func typingInvalidValue() async throws {
    let (model, connector) = try await documents()
    model.edit(row: 0)
    let editor = try #require(model.editor)
    let price = try node(editor, "price")
    editor.setPendingText("twenty", for: price)
    #expect(editor.document.issue(for: price) == nil)  // not judged while typing
    editor.commitText(for: price)
    #expect(editor.document.issue(for: price) == .invalidDouble)
    #expect(editor.hasChanges)  // Save stays available, and explains
    #expect(!(await editor.save()))
    #expect(editor.gate.problem?.title == "Some values aren't valid")
    #expect(connector.calls.writes.isEmpty)
    #expect(!editor.setRawMode(true))  // raw EJSON can't show a value that doesn't validate
    #expect(!editor.isRawMode)
}

@Test("a renamed field applies when saving, without pressing Return", .spec("EDT-01"))
func typingFieldNameThenSaving() async throws {
    let (model, connector) = try await documents()
    model.edit(row: 0)
    let editor = try #require(model.editor)
    editor.setPendingKey("tier", for: try node(editor, "plan"))
    #expect(editor.hasChanges)
    #expect(await editor.save())
    #expect(stored(connector)?.keys == ["_id", "name", "email", "price", "at", "tier"])
    guard case .update(_, let update)? = connector.calls.writes.last else {
        Issue.record("expected an update")
        return
    }
    #expect(update == ["$set": ["tier": "pro"], "$unset": ["plan": ""]])
}

@Test("raw EJSON and a time-zone switch apply what was typed first", .spec("EDT-02", "EDT-08"))
func typedTextAppliesBeforeSwitching() async throws {
    let (model, _) = try await documents()
    model.edit(row: 0)
    let editor = try #require(model.editor)
    let name = try node(editor, "name")
    editor.setPendingText("Bea", for: name)
    editor.commitKey(for: name)  // nothing typed for the name: no-op
    #expect(editor.setRawMode(true))
    #expect(editor.rawText.contains("\"Bea\""))
    #expect(editor.setRawMode(false))

    let at = try node(editor, "at")
    editor.setTimeZone(.gmt)
    editor.setPendingText("2026-01-01 10:00", for: at)
    editor.setTimeZone(try #require(TimeZone(identifier: "Asia/Tokyo")))  // typed in UTC, applied in UTC
    #expect(editor.document[at]?.value == .date(1_767_261_600_000))
    #expect(editor.document.editText(of: at, timeZone: editor.timeZone) == "2026-01-01T19:00:00.000+09:00")
    editor.setTimeZone(editor.timeZone)  // the same zone: nothing to do
}

// QA F-M7-8: the raw text was one line, and text that didn't parse said only "The Extended JSON isn't valid".
@Test("raw mode shows a field per line, and text that doesn't parse says where", .spec("EDT-02"))
func rawModeLayoutAndErrors() async throws {
    let (model, _) = try await documents()
    model.edit(row: 0)
    let editor = try #require(model.editor)
    #expect(editor.setRawMode(true))
    #expect(editor.rawText.hasPrefix("{\n  \"_id\": 1,\n  \"name\": \"Ann\",\n"))
    editor.rawText = editor.rawText.replacingOccurrences(of: "\"Ann\"", with: "Ann")
    #expect(!editor.setRawMode(false))
    #expect(
        editor.rawError
            == "Line 3, column 11: expected a value: text in double quotes, a number, true, false or null.")
    // The editor marks the place: the "A" of Ann, in UTF-16 as text views count.
    let ann = (editor.rawText as NSString).range(of: "Ann").location
    #expect(editor.rawErrorOffset == ann)
    editor.rawText += " "  // editing moves what the mark points at, so it goes; the message stays until the next try
    #expect(editor.rawErrorOffset == nil && editor.rawError != nil)
    #expect(!editor.setRawMode(false) && editor.rawErrorOffset == ann)
    guard case .failure(let problem) = editor.currentDocument() else {
        Issue.record("the text parsed")
        return
    }
    #expect(problem.title == "The Extended JSON isn't valid" && problem.message == editor.rawError)
    #expect(problem.details?.contains("SPECIAL_EXPECTED") == true)
    editor.rawText = editor.rawText.replacingOccurrences(of: "Ann", with: "\"Bea\"")
    #expect(editor.setRawMode(false) && editor.rawError == nil && editor.rawErrorOffset == nil)
    #expect(editor.document.document["name"] == "Bea")
}

@Test("the date picker keeps the milliseconds it can't show", .spec("EDT-08"))
func datePickerKeepsMilliseconds() async throws {
    let (model, connector) = try await documents()
    model.edit(row: 0)
    let editor = try #require(model.editor)
    let at = try node(editor, "at")
    try editor.document.setValue(.date(1_727_526_342_123), for: at)  // 12:25:42.123Z
    editor.setDate(Date(timeIntervalSince1970: 1_800_000_000), for: at)
    #expect(editor.document[at]?.value == .date(1_800_000_042_123))  // seconds and milliseconds kept
    editor.setDate(Date(timeIntervalSince1970: 1_800_000_030.5), for: at)  // the same minute: unchanged
    #expect(editor.document[at]?.value == .date(1_800_000_042_123))
    editor.setDate(Date(timeIntervalSince1970: 0), for: try node(editor, "name"))  // not a date: ignored
    #expect(await editor.save())
    #expect(stored(connector)?["at"] == .date(1_800_000_042_123))
}

// MARK: - Confirmation and closing (EDT-05, CONN-08)

@Test(
    "closing the editor cancels its pending confirmation, so nothing it asked for is written later",
    .spec("EDT-05", "CONN-08"))
func closingCancelsConfirmation() async throws {
    let (model, connector) = try await documents(connection: ConnectionSafetyFlags(environment: .production))
    model.edit(row: 0)
    let editor = try #require(model.editor)
    editor.setPendingText("Bea", for: try node(editor, "name"))
    #expect(!(await editor.save()))  // production asks first
    #expect(model.gate.pending?.summary.confirmVerb == "Update")
    model.editor = nil  // Cancel
    #expect(model.gate.pending == nil)
    #expect(!(await model.gate.confirm()))
    #expect(connector.calls.writes.isEmpty && stored(connector)?["name"] == "Ann")

    // Confirming while the editor is open writes and closes it.
    model.edit(row: 0)
    let again = try #require(model.editor)
    again.setPendingText("Cy", for: try node(again, "name"))
    #expect(!(await again.save()))
    #expect(await model.gate.confirm())
    #expect(stored(connector)?["name"] == "Cy" && model.editor == nil)
}

@Test("a save that finishes after its editor closed doesn't close the editor open now", .spec("EDT-03"))
func lateSaveKeepsCurrentEditor() async throws {
    let (model, _) = try await documents([person, ["_id": 2, "name": "Bo"]])
    model.edit(row: 0)
    let first = try #require(model.editor)
    model.edit(row: 1)
    let second = try #require(model.editor)
    first.onSaved(first)
    #expect(model.editor === second)
    second.onSaved(second)
    #expect(model.editor == nil)
}

@Test("after Load Server Version, saving the fresh editor closes it", .spec("EDT-03"))
func savingTheServerVersionCloses() async throws {
    let (model, connector) = try await documents()
    model.edit(row: 0)
    let editor = try #require(model.editor)
    editor.setPendingText("Bea", for: try node(editor, "name"))
    var renamed = person.map { ($0.key, $0.value) }
    renamed[1] = ("name", "Zed")
    connector.setDocuments([ns: [try BSONDocument(renamed)]])  // someone changed the name meanwhile
    #expect(!(await editor.save()))
    let fresh = try #require(editor.reloadFromServer())
    model.editor = fresh  // the sheet's onReplace
    fresh.setPendingText("Cy", for: try node(fresh, "name"))
    #expect(await fresh.save())
    #expect(model.editor == nil)
    #expect(stored(connector)?["name"] == "Cy")
}

@Test("an agent's document is read-only until unlocked", .spec("EDT-01"))
func lockedEditorDoesNotWrite() async throws {
    let (model, connector) = try await documents()
    model.edit(row: 0, locked: true)
    let editor = try #require(model.editor)
    #expect(editor.isLocked)
    try editor.document.setText("Bea", for: try node(editor, "name"))
    #expect(!(await editor.save()))
    #expect(connector.calls.writes.isEmpty)
    editor.unlock()
    #expect(await editor.save())
    #expect(stored(connector)?["name"] == "Bea")
}

@Test("Load Server Version clears the old conflict message", .spec("EDT-03"))
func reloadClearsConflictMessage() async throws {
    let (model, connector) = try await documents()
    model.edit(row: 0)
    let editor = try #require(model.editor)
    editor.setPendingText("Bea", for: try node(editor, "name"))
    var changed = person.map { ($0.key, $0.value) }
    changed[1] = ("name", "Zed")
    connector.setDocuments([ns: [try BSONDocument(changed)]])
    #expect(!(await editor.save()))
    #expect(editor.gate.problem?.title == "The document changed on the server")
    let fresh = try #require(editor.reloadFromServer())
    #expect(fresh.gate.problem == nil)
    #expect(fresh.document.document["name"] == "Zed" && !fresh.hasUnsavedChanges)
}

@Test("a replace can't revert a field someone else changed meanwhile", .spec("EDT-03"))
func replaceDetectsConcurrentChange() async throws {
    let (model, connector) = try await documents()
    model.edit(row: 0)
    let editor = try #require(model.editor)
    let moved = try editor.document.moveDown(try node(editor, "name"))  // a reorder needs a replace
    #expect(moved)
    var changed = person.map { ($0.key, $0.value) }
    changed[5] = ("plan", "free")  // a field the editor didn't touch
    connector.setDocuments([ns: [try BSONDocument(changed)]])
    #expect(!(await editor.save()))
    #expect(editor.conflict != nil)
    #expect(stored(connector)?["plan"] == "free")
}

@Test(
    "a document too large for the whole-document guard still saves, guarded by its changed fields", .spec("EDT-03"))
func largeReplaceSaves() async throws {
    let large: BSONDocument = [
        "_id": 1, "name": "Ann", "blob": .string(String(repeating: "x", count: 8 * 1_048_576)), "plan": "pro",
    ]
    let (model, connector) = try await documents([large])
    model.edit(row: 0)
    let editor = try #require(model.editor)
    let moved = try editor.document.moveDown(try node(editor, "name"))  // a reorder: saved as a replace
    #expect(moved)
    let update = try #require(try editor.pendingUpdate().get())
    #expect(update.requiresReplace && editor.guardsOnlyChangedFields(update))
    editor.usesConflictGuard = false
    #expect(editor.guardsOnlyChangedFields(update))  // a replace is guarded whatever the setting
    #expect(await editor.save())
    guard case .replace(let filter)? = connector.calls.writes.last else {
        Issue.record("expected a replace")
        return
    }
    #expect(filter == ["_id": 1])  // a reorder changes no value
    #expect(stored(connector)?.keys == ["_id", "blob", "name", "plan"])
}

@Test("unsaved changes include a new document, typed text, an invalid value and a pending change", .spec("EDT-01"))
func unsavedChanges() async throws {
    let (model, _) = try await documents()
    model.edit(row: 0)
    let editor = try #require(model.editor)
    #expect(!editor.hasUnsavedChanges)
    let name = try node(editor, "name")
    editor.setPendingText("Ann", for: name)  // retyped as it was
    #expect(!editor.hasUnsavedChanges)
    editor.setPendingText("x", for: name)
    #expect(editor.hasUnsavedChanges)
    editor.setPendingText("Ann", for: name)
    #expect(editor.setRawMode(true))
    editor.rawText = "{ not json"
    #expect(editor.hasUnsavedChanges)  // text that doesn't parse would be lost
    editor.rawText = EJSONText.string(person)
    #expect(!editor.hasUnsavedChanges)
    model.insertDocument()
    #expect(model.editor?.hasUnsavedChanges == true)
}

// MARK: - Data safety

@Test(
    "a replace is guarded even with conflict detection off, so it never reverts a change made meanwhile",
    .spec("EDT-03"))
func replaceAlwaysGuarded() async throws {
    let (model, connector) = try await documents()
    model.edit(row: 0)
    let editor = try #require(model.editor)
    editor.usesConflictGuard = false
    let moved = try editor.document.moveDown(try node(editor, "name"))  // a reorder: saved as a replace
    #expect(moved)
    let other = try await connector.connect(to: ConnectionProfile(name: "y", uri: "mongodb://h"))
    _ = try await other.update(["_id": 1], with: ["$set": ["plan": "free"]], in: ns, multi: false)
    #expect(!(await editor.save()))
    #expect(editor.conflict != nil)
    #expect(stored(connector)?["plan"] == "free", "the other client's change stays")
}

@Test(
    "saving a new document again after a failure sends the same _id, so it can't be inserted twice", .spec("EDT-05"))
func insertRetryKeepsItsID() async throws {
    let (model, connector) = try await documents()
    model.insertDocument()
    let editor = try #require(model.editor)
    try editor.document.addField(named: "note", value: "hello")
    // The first attempt reaches the server, but its reply is lost.
    connector.failNextInsertAfterApplying(with: Problem(title: "Can't reach the server", message: "Connection lost."))
    #expect(!(await editor.save()))
    #expect(await editor.save())
    let saved = connector.documents(in: ns).filter { $0["note"] == "hello" }
    #expect(saved.count == 2, "the fake keeps both; a server refuses the second as a duplicate _id")
    #expect(saved[0]["_id"] != nil && saved[0]["_id"] == saved[1]["_id"])
}

@Test(
    "a document Extended JSON can't show exactly stays in the tree, so raw mode never writes untouched fields",
    .spec("EDT-02"),
    arguments: [
        ["_id": 1, "meta": ["$oid": "5f0000000000000000000000"]],
        ["_id": 1, "n": ["$numberLong": "42"]],
        ["_id": 1, "d": ["$date": "2024-01-01T00:00:00Z"]],
    ] as [BSONDocument])
func rawModeRefusesWrapperShapedFields(_ document: BSONDocument) async throws {
    let (model, connector) = try await documents([document])
    model.edit(row: 0)
    let editor = try #require(model.editor)
    #expect(!editor.setRawMode(true))
    #expect(!editor.isRawMode)
    #expect(model.gate.problem?.title == "This document can't be shown as text")
    #expect(!editor.hasChanges)
    #expect(connector.calls.writes.isEmpty)
}

@Test("ordinary documents switch to raw mode and back without a change", .spec("EDT-02"))
func rawModeRoundTripsOrdinaryDocuments() async throws {
    let (model, _) = try await documents()
    model.edit(row: 0)
    let editor = try #require(model.editor)
    #expect(editor.setRawMode(true))
    #expect(editor.setRawMode(false))
    #expect(!editor.hasChanges)
}
