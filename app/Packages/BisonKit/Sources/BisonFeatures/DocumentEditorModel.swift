import BSONCore
import BisonDomain
import BisonDriver
import Foundation
import Observation
import SuiteCore

/// Editing one document (EDT-01…03, EDT-05, EDT-08): a typed tree or raw Extended JSON, a diff preview, and a save
/// that writes only the changed paths, guarded against concurrent changes.
@Observable
public final class DocumentEditorModel: Identifiable {
    public enum Mode {
        /// Editing an existing document; `original` is what was loaded.
        case edit(original: BSONDocument)
        /// A new document (blank, from a template, or a duplicate).
        case insert
    }

    /// Whether the editor has the whole document yet. A row read with a projection holds only some of the fields,
    /// and saving it would delete the others, so an editor opened on one reads the whole document by `_id` first
    /// (`loadIfNeeded()`) and can't be edited or saved until it arrives.
    public enum Loading: Equatable {
        case loaded
        case loading
        /// The document no longer exists (see `goneProblem`).
        case gone
        /// Reading it failed; it can be tried again.
        case failed(Problem)
    }

    public let id = UUID()
    public let namespace: MongoNamespace
    public private(set) var mode: Mode
    public var document: EditableDocument
    public private(set) var loading: Loading = .loaded
    /// Opened by an agent (`show_document`, SPEC §6.4): read-only until the user unlocks it.
    public private(set) var isLocked: Bool
    /// The `_id` an insert without one is sent with, made on the first save (see `save()`).
    private var generatedInsertID: BSONValue?
    /// Raw EJSON mode (EDT-02). Switching validates; an invalid text keeps the editor in raw mode.
    public private(set) var isRawMode = false
    public var rawText = "" {
        // The mark points into the text it was found in: an edit moves what it points at.
        didSet { if rawErrorOffset != nil, !rawText.utf8.elementsEqual(oldValue.utf8) { rawErrorOffset = nil } }
    }
    public private(set) var rawError: String?
    /// Where the raw text stopped parsing (UTF-16), to mark in the editor; nil when the error has no place.
    public private(set) var rawErrorOffset: Int?
    /// Dates are shown and typed in this zone (EDT-08); values are always stored as UTC milliseconds.
    /// `setTimeZone(_:)` switches it, applying a date being typed in the zone it was typed in.
    public private(set) var timeZone: TimeZone = .current
    /// EDT-03: add the original values of changed fields to the filter, so a concurrent change is detected.
    public var usesConflictGuard = true
    /// Set when saving found the document changed (or gone) on the server: its current version, or nil if deleted.
    public private(set) var conflict: ConflictState?
    public let gate: WriteGate
    /// Called after a successful save, with the editor that saved, so the results reload. An editor from "Load Server
    /// Version" inherits it, so it must not assume which editor saved.
    public var onSaved: (DocumentEditorModel) -> Void = { _ in }
    public private(set) var didSave = false

    public enum ConflictState: Equatable {
        case changed(BSONDocument)
        case deleted
    }

    private let client: any DatabaseClient
    /// The `_id` of the document to read before editing (see `Loading`).
    private var pendingID: BSONValue?
    /// The read in progress. The editor owns it rather than the sheet's task, so closing the sheet mid-read can't
    /// leave the editor loading forever: showing it again waits for the same read.
    private var reading: Task<Void, Never>?
    /// The server-side time limit of that read and of the save (the user's query setting).
    private let timeLimitMS: Int32

    public init(
        namespace: MongoNamespace, mode: Mode, document: BSONDocument, client: any DatabaseClient, gate: WriteGate,
        locked: Bool = false, timeLimitMS: Int32 = FindQuery.defaultMaxTimeMS
    ) {
        self.namespace = namespace
        self.mode = mode
        self.document = EditableDocument(
            document,
            lockIdentifier: {
                if case .edit = mode { return true }
                return false
            }())
        self.client = client
        self.gate = gate
        self.isLocked = locked
        self.timeLimitMS = timeLimitMS
    }

    /// An editor for a document known only by its `_id` (a row read with a projection): `loadIfNeeded()` reads the
    /// whole document. As a copy, the editor inserts a duplicate of it without its `_id`.
    public convenience init(
        namespace: MongoNamespace, loadingDocumentWithID id: BSONValue, asCopy: Bool = false,
        client: any DatabaseClient, gate: WriteGate, locked: Bool = false,
        timeLimitMS: Int32 = FindQuery.defaultMaxTimeMS
    ) {
        let placeholder: BSONDocument = asCopy ? [:] : ["_id": id]
        self.init(
            namespace: namespace, mode: asCopy ? .insert : .edit(original: placeholder), document: placeholder,
            client: client, gate: gate, locked: locked, timeLimitMS: timeLimitMS)
        pendingID = id
        loading = .loading
    }

    /// Reads the whole document the editor was opened for, unless it has it already or it's gone. A read already
    /// running is waited for, not repeated.
    public func loadIfNeeded() async {
        guard pendingID != nil, loading != .loaded, loading != .gone else { return }
        let read = reading ?? Task { await readWholeDocument() }
        reading = read
        await read.value
        if reading == read { reading = nil }
    }

    private func readWholeDocument() async {
        guard let id = pendingID else { return }
        loading = .loading
        do {
            let filter: BSONDocument = ["_id": ["$eq": id]]
            let query = FindQuery(filter: filter, limit: 1, maxTimeMS: timeLimitMS)
            guard let found = try await client.find(query, in: namespace).documents.first else {
                loading = .gone
                return
            }
            if isInsert {
                let copy = (try? BSONDocument(found.filter { $0.key != "_id" }.map { ($0.key, $0.value) })) ?? found
                document = EditableDocument(copy, lockIdentifier: false)
            } else {
                mode = .edit(original: found)
                document = EditableDocument(found)
            }
            pendingID = nil
            loading = .loaded
        } catch {
            let underlying = Problem.unexpected(error)
            loading = .failed(
                Problem(
                    title: String(
                        localized: "documentEditor.couldntReadTheDocument", defaultValue: "Couldn't read the document"),
                    message: String(
                        localized: "documentEditor.beforeEditingBisonReads",
                        defaultValue:
                            "Before editing, Tallhorn reads the whole document from the server, and that failed."
                    ),
                    recoverySuggestion: String(
                        localized: "documentEditor.tryAgainOrCheck", defaultValue: "Try again, or check the connection."
                    ),
                    details: [underlying.title, underlying.message, underlying.details].compactMap { $0 }
                        .joined(separator: "\n")))
        }
    }

    /// What the editor says when the document it was opened for no longer exists.
    public static var goneProblem: Problem {
        Problem(
            title: String(localized: "documentEditor.theDocumentIsGone", defaultValue: "The document no longer exists"),
            message: String(
                localized: "documentEditor.itWasDeletedAfter",
                defaultValue: "It was deleted after the results were loaded, so there's nothing to edit."),
            recoverySuggestion: String(
                localized: "documentEditor.closeTheEditorAnd", defaultValue: "Close the editor and run the query again."
            ))
    }

    /// Lets the user edit a document an agent opened read-only (SPEC §6.4).
    /// The document can't be saved however it's opened: it comes from a view, or it has no `_id` to find it again by
    /// (a view's `$project: { _id: 0 }`, `system.profile`), and `{ _id: null }` would match another document.
    public var isReadOnly = false

    /// Whether Unlock may make the document editable.
    public var canUnlock: Bool {
        guard !isReadOnly else { return false }
        if case .edit(let original) = mode { return original["_id"] != nil }
        return true
    }

    public func unlock() {
        guard canUnlock else { return }
        isLocked = false
    }

    // MARK: Typing (EDT-01)

    /// A keystroke in a value field: kept exactly as typed, never parsed or reformatted while the user types.
    public func setPendingText(_ text: String, for id: EditableDocument.NodeID) {
        try? document.setPendingText(text, for: id)
    }

    /// Return or leaving a value field: stores the typed value, or keeps the text with its error shown inline.
    public func commitText(for id: EditableDocument.NodeID) {
        try? document.commitText(for: id, timeZone: timeZone)
    }

    /// A keystroke in a field-name field.
    public func setPendingKey(_ key: String, for id: EditableDocument.NodeID) {
        try? document.setPendingKey(key, for: id)
    }

    /// Return or leaving a field-name field: renames the field.
    public func commitKey(for id: EditableDocument.NodeID) {
        try? document.commitKey(for: id)
    }

    /// Switches the zone dates are shown and typed in; a date still being typed applies in the zone it was typed in.
    public func setTimeZone(_ zone: TimeZone) {
        guard zone != timeZone else { return }
        document.commitPendingEdits(timeZone: timeZone)
        timeZone = zone
    }

    /// The date picker (EDT-08). It sets the date to the minute, so the value keeps its seconds and milliseconds.
    public func setDate(_ date: Date, for id: EditableDocument.NodeID) {
        guard case .date(let ms)? = document[id]?.value else { return }
        let picked = EditableValue.millis(fromPickedMinute: date, keepingSecondsOf: ms)
        guard picked != ms else { return }
        try? document.setValue(.date(picked), for: id)
    }

    public var isInsert: Bool {
        if case .insert = mode { return true }
        return false
    }

    public var title: String {
        switch mode {
        case .insert: String(localized: "documentEditor.newDocument", defaultValue: "New Document")
        case .edit(let original):
            String(
                localized: "documentEditor.edit",
                defaultValue:
                    "Edit \(original["_id"].map { ShellSyntax.render($0) } ?? String(localized: "documentEditor.document", defaultValue: "Document"))"
            )
        }
    }

    // MARK: Raw mode (EDT-02)

    static var rawModeUnavailable: Problem {
        Problem(
            title: String(
                localized: "documentEditor.rawModeUnavailable", defaultValue: "This document can't be shown as text"),
            message: String(
                localized: "documentEditor.rawModeUnavailableMessage",
                defaultValue:
                    "It has a field that Extended JSON would read back as another type (an object such as { \"$oid\": … }), so editing it as text could change data you didn't touch."
            ),
            recoverySuggestion: String(
                localized: "documentEditor.rawModeUnavailableRecovery", defaultValue: "Edit it in the tree instead."))
    }

    /// Switches between the tree and raw EJSON. Returns false when it can't: the raw text doesn't parse (staying in raw
    /// mode), or a value typed in the tree doesn't validate (staying in the tree, with the error shown).
    @discardableResult
    public func setRawMode(_ raw: Bool) -> Bool {
        guard raw != isRawMode else { return true }
        if raw {
            guard document.commitPendingEdits(timeZone: timeZone) else { return false }
            let text = EJSONText.indentedString(document.document)
            // Extended JSON reads a subdocument shaped like a type wrapper (`{ "$oid": "…" }`, `{ "$numberLong": "42" }`)
            // as that type: such a document would come back changed, and saving would write fields the user never
            // touched. It stays in the tree, which shows it exactly.
            let reparsed = try? IntegerWidths.restoring(EJSONText.document(from: text), like: document.document)
            guard reparsed?.bytes == document.document.bytes else {
                gate.problem = Self.rawModeUnavailable
                return false
            }
            rawText = text
            rawError = nil
            rawErrorOffset = nil
            isRawMode = true
            return true
        }
        do {
            let parsed = IntegerWidths.restoring(try EJSONText.document(from: rawText), like: document.document)
            if case .edit(let original) = mode, parsed["_id"] != original["_id"] {
                rawError = String(
                    localized: "documentEditor.theIdCantBe",
                    defaultValue: "The _id can't be changed. Duplicate the document to create a new one.")
                rawErrorOffset = nil
                return false
            }
            document = EditableDocument(parsed, lockIdentifier: document.lockIdentifier)
            rawError = nil
            rawErrorOffset = nil
            isRawMode = false
            return true
        } catch {
            rawError = EJSONText.explanation(of: error, in: rawText)
            rawErrorOffset = EJSONText.errorOffset(of: error, in: rawText)
            return false
        }
    }

    /// The document as it will be saved (parsing raw text when in raw mode).
    public func currentDocument() -> Result<BSONDocument, Problem> {
        guard isRawMode else {
            guard document.isValid else {
                return .failure(
                    Problem(
                        title: String(
                            localized: "documentEditor.someValuesArentValid", defaultValue: "Some values aren't valid"),
                        message: String(
                            localized: "documentEditor.fixTheHighlightedFields",
                            defaultValue: "Fix the highlighted fields before saving.")))
            }
            return .success(document.document)
        }
        do {
            return .success(IntegerWidths.restoring(try EJSONText.document(from: rawText), like: document.document))
        } catch {
            return .failure(
                Problem(
                    title: String(
                        localized: "documentEditor.theExtendedJsonIsnt", defaultValue: "The Extended JSON isn't valid"),
                    message: EJSONText.explanation(of: error, in: rawText),
                    details: error.syntax == nil ? nil : error.message))
        }
    }

    // MARK: Diff preview (EDT-03)

    /// What saving would change; nil when nothing changed (or when inserting).
    public func pendingUpdate() -> Result<DocumentUpdate?, Problem> {
        guard case .edit(let original) = mode else { return .success(nil) }
        switch currentDocument() {
        case .failure(let problem): return .failure(problem)
        case .success(let edited):
            do {
                return .success(try DocumentDiff.update(from: original, to: edited))
            } catch {
                return .failure(Problem(title: error.message, message: error.recoverySuggestion))
            }
        }
    }

    /// Whether there's something to save: a new document, text typed in the tree, or a change.
    public var hasChanges: Bool {
        guard loading == .loaded else { return false }
        if isInsert || hasTypedEdits { return true }
        if case .success(let update?) = pendingUpdate() { return !update.changes.isEmpty || update.requiresReplace }
        return false
    }

    /// Whether closing or replacing the editor would lose the user's work: a new document, typed text, a value that
    /// doesn't validate, or a change to save.
    public var hasUnsavedChanges: Bool {
        guard loading == .loaded else { return false }
        if isInsert || hasTypedEdits { return true }
        switch pendingUpdate() {
        case .success(let update): return update != nil
        case .failure: return true
        }
    }

    private var hasTypedEdits: Bool { !isRawMode && document.hasPendingEdits(timeZone: timeZone) }

    /// Whether saving `update` (a replace, which is always guarded) can check only its changed fields for concurrent
    /// changes, because the document is too large to carry the whole-document guard
    /// (`DocumentUpdate.canGuardWholeDocument`).
    public func guardsOnlyChangedFields(_ update: DocumentUpdate) -> Bool {
        guard update.requiresReplace, case .edit(let original) = mode,
            case .success(let edited) = currentDocument()
        else { return false }
        return !DocumentUpdate.canGuardWholeDocument(original, replacement: edited)
    }

    /// The tree's type menu: converts the value exactly when it can; otherwise starts from an empty value of the new
    /// type rather than lose data silently.
    public func changeType(of id: EditableDocument.NodeID, to type: BSONEditType) {
        do {
            try document.changeType(of: id, to: type)
        } catch {
            try? document.replaceWithDefault(of: id, type: type)
        }
    }

    // MARK: Save

    /// Saves through the write gate (which may ask for confirmation first). Returns true when saved right away. Text
    /// still being typed in the tree is applied first (⌘S while typing saves what's in the field). Never writes while
    /// the editor is locked or still reading the whole document.
    @discardableResult
    public func save() async -> Bool {
        guard !isLocked, loading == .loaded else { return false }
        conflict = nil
        if !isRawMode, !document.commitPendingEdits(timeZone: timeZone) { return reportInvalid() }
        switch mode {
        case .insert:
            guard case .success(var new) = currentDocument() else { return reportInvalid() }
            // A new document gets its `_id` here, once: saving again after a failure whose outcome is unknown (a time
            // limit, a lost connection) then can't add the document twice; the server refuses the second `_id`.
            if new["_id"] == nil {
                let id = generatedInsertID ?? .objectId(.generate())
                generatedInsertID = id
                new = (try? BSONDocument([("_id", id)] + new.map { ($0.key, $0.value) })) ?? new
            }
            let namespace = namespace
            return await gate.request(.insert(namespace, documents: [new])) { [weak self] in
                guard let self else { return }
                _ = try await client.insert([new], into: namespace, maxTimeMS: timeLimitMS)
                finishSave()
            }
        case .edit(let original):
            let update: DocumentUpdate
            switch pendingUpdate() {
            case .failure(let problem):
                gate.problem = problem
                return false
            case .success(nil):
                didSave = true
                return true  // nothing to write
            case .success(let found?):
                update = found
            }
            guard case .success(let edited) = currentDocument() else { return reportInvalid() }
            // Never `{ _id: null }`, which matches every document without an `_id`: such a document isn't saved.
            guard !isReadOnly, let id = original["_id"] else { return false }
            let idFilter: BSONDocument = ["_id": id]
            let wholeDocument = DocumentUpdate.canGuardWholeDocument(original, replacement: edited)
            // A field write always carries its guard: it writes whole top-level fields, and would otherwise revert
            // a change made inside one of them since the document was read (QA review D7). A replace writes the whole
            // document, so unguarded it would silently revert changes to fields the user never touched.
            let filter =
                usesConflictGuard || update.writesFields || update.requiresReplace
                ? update.conflictGuard(for: original, wholeDocument: wholeDocument) : idFilter
            let namespace = namespace
            let write = update.write(replacingWith: edited)
            return await gate.request(write.operation(in: namespace, filter: filter), affectedCount: 1) {
                [weak self] in
                guard let self else { return }
                let result = try await write.perform(
                    on: client, filter: filter, in: namespace, maxTimeMS: timeLimitMS)
                if result.matched == 0 {
                    try await detectConflict(idFilter: idFilter)
                    return
                }
                finishSave()
            }
        }
    }

    /// Nothing matched the guarded filter: the document changed or disappeared since it was loaded.
    private func detectConflict(idFilter: BSONDocument) async throws {
        let current = try await client.find(FindQuery(filter: idFilter, limit: 1), in: namespace).documents.first
        conflict = current.map { .changed($0) } ?? .deleted
        throw Problem(
            title: current == nil
                ? String(localized: "documentEditor.theDocumentWasDeleted", defaultValue: "The document was deleted")
                : String(
                    localized: "documentEditor.theDocumentChangedOn", defaultValue: "The document changed on the server"
                ),
            message: current == nil
                ? String(
                    localized: "documentEditor.someoneDeletedItAfter",
                    defaultValue: "Someone deleted it after you opened it. Your changes weren't saved.")
                : String(
                    localized: "documentEditor.someoneChangedItAfter",
                    defaultValue: "Someone changed it after you opened it. Your changes weren't saved."),
            recoverySuggestion: current == nil
                ? String(
                    localized: "documentEditor.copyYourChangesThen",
                    defaultValue: "Copy your changes, then close the editor.")
                : String(
                    localized: "documentEditor.reviewTheServersVersion",
                    defaultValue: "Review the server's version, then save again or discard your changes."))
    }

    /// After a conflict: start again from the server's version (your edits are discarded). The conflict's message
    /// goes too: it was about the version being replaced.
    public func reloadFromServer() -> DocumentEditorModel? {
        guard case .changed(let current)? = conflict else { return nil }
        let editor = DocumentEditorModel(
            namespace: namespace, mode: .edit(original: current), document: current, client: client, gate: gate,
            timeLimitMS: timeLimitMS)
        editor.onSaved = onSaved
        editor.timeZone = timeZone
        gate.problem = nil
        return editor
    }

    private func finishSave() {
        didSave = true
        onSaved(self)
    }

    private func reportInvalid() -> Bool {
        if case .failure(let problem) = currentDocument() { gate.problem = problem }
        return false
    }
}
