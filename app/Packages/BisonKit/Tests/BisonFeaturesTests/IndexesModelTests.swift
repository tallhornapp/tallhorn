import BSONCore
import BisonDomain
import BisonFeatures
import BisonTestSupport
import Foundation
import SuiteCore
import SuiteTestSupport
import Testing

private let ns = MongoNamespace(database: "qa_shop", collection: "orders")
private let en = Locale(identifier: "en_US")

private func makeModel(connection: ConnectionSafetyFlags = ConnectionSafetyFlags()) async throws
    -> (IndexesModel, ScriptedDatabaseConnector)
{
    let connector = ScriptedDatabaseConnector()
    let client = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    return (IndexesModel(namespace: ns, client: client, connection: connection), connector)
}

private func draft(_ field: String, _ kind: IndexDraft.KeyKind = .ascending, name: String = "") -> IndexDraft {
    IndexDraft(keys: [IndexDraft.Key(field: field, kind: kind)], name: name)
}

@Test("the list loads once, and failures become a Problem", .spec("IDX-01"))
func loadIndexes() async throws {
    let (model, connector) = try await makeModel()
    #expect(model.indexes == .idle && model.sortedIndexes.isEmpty)
    await model.loadIfNeeded()
    await model.loadIfNeeded()
    #expect(connector.calls.listIndexes == 1)
    #expect(model.indexes.value?.map(\.name) == ["_id_"])

    connector.failListIndexes(with: Problem(title: "Not authorized", message: "listIndexes denied"))
    await model.refresh()
    #expect(model.indexes.problem?.title == "Not authorized")
    connector.failListIndexes(with: nil)
    await model.refresh()
    #expect(model.indexes.value?.count == 1)
}

@Test("a list the section stopped waiting for isn't a failure, and loads when the section is back", .spec("IDX-01"))
func cancelledIndexListLoadsAgain() async throws {
    let (model, connector) = try await makeModel()
    connector.failListIndexes(with: CancellationError())
    await model.loadIfNeeded()
    #expect(model.indexes == .idle)
    connector.failListIndexes(with: nil)
    await model.loadIfNeeded()
    #expect(model.indexes.value?.map(\.name) == ["_id_"])

    connector.failListIndexes(with: CancellationError())
    await model.refresh()
    #expect(model.indexes.value?.map(\.name) == ["_id_"])  // a refresh that stopped keeps the list it had
}

@Test("creating from the form: invalid drafts stay open with issues; valid ones create and refresh", .spec("IDX-02"))
func createIndex() async throws {
    let (model, connector) = try await makeModel()
    await model.loadIfNeeded()
    #expect(!(await model.createIndex()))  // no form open

    model.beginCreate()
    #expect(model.draft?.keysDocument == IndexDraft().keysDocument && model.draft?.keys.count == 1)
    #expect(!(await model.createIndex()))
    #expect(model.draftIssues == [IndexDraftIssue(.key(0), "Enter a field name.")])
    #expect(connector.calls.indexWrites.isEmpty)

    model.draft = draft("status", name: "by_status")
    model.draft?.expireAfterSeconds = 3_600
    // A TTL index deletes documents on its own, so it asks first, over the form, with the warning.
    #expect(!(await model.createIndex()))
    #expect(model.gate.pending?.summary.warnings.map(\.code) == [.expiringIndex])
    #expect(model.draft != nil && connector.calls.indexWrites.isEmpty)
    #expect(await model.gate.confirm())
    #expect(model.draftIssues.isEmpty && model.draft == nil)
    #expect(
        connector.calls.indexWrites == [
            .create(keys: ["status": .int32(1)], options: ["name": "by_status", "expireAfterSeconds": .int32(3_600)])
        ])
    #expect(model.indexes.value?.map(\.name) == ["_id_", "by_status"])
    #expect(IndexesModel.flags(try #require(model.indexes.value?.last)) == ["TTL 1h"])

    model.beginCreate(draft("n"))
    #expect(await model.createIndex())
    #expect(connector.calls.indexWrites.last == .create(keys: ["n": .int32(1)], options: [:]))

    model.cancelCreate()
    #expect(model.draft == nil && model.draftIssues.isEmpty)
}

@Test("creating on production waits for confirmation; failures keep the form open", .spec("IDX-02"))
func createIndexConfirmedAndFailing() async throws {
    let (model, connector) = try await makeModel(connection: ConnectionSafetyFlags(environment: .production))
    model.beginCreate(draft("a"))
    #expect(!(await model.createIndex()))
    #expect(model.gate.pending?.summary.title == "Create index")
    #expect(model.gate.pending?.requiredTyping == nil)
    connector.failWrites(with: Problem(title: "Index build failed", message: "duplicate key"))
    #expect(!(await model.gate.confirm()))
    #expect(model.gate.problem?.title == "Index build failed")
    #expect(model.draft != nil)

    connector.failWrites(with: nil)
    await model.createIndex()
    #expect(await model.gate.confirm())
    #expect(model.draft == nil)
    #expect(model.indexes.value?.map(\.name) == ["_id_", "a_1"])
}

@Test("closing the Create Index form cancels the confirmation it asked for", .spec("IDX-02", "CONN-08"))
func cancellingFormCancelsConfirmation() async throws {
    let (model, connector) = try await makeModel(connection: ConnectionSafetyFlags(environment: .production))
    model.beginCreate(draft("a"))
    #expect(!(await model.submitDraft()))
    #expect(model.gate.pending != nil)
    model.cancelCreate()
    #expect(model.gate.pending == nil)
    #expect(!(await model.gate.confirm()))  // nothing left to confirm: the cancelled index is never created
    #expect(connector.calls.indexWrites.isEmpty)
}

@Test("write problems belong to the form: shown while it's open, gone with it", .spec("IDX-02", "CONN-17"))
func problemsBelongToTheForm() async throws {
    let (readOnly, _) = try await makeModel(connection: ConnectionSafetyFlags(isReadOnly: true))
    readOnly.beginCreate(draft("a"))
    #expect(!(await readOnly.submitDraft()))
    #expect(readOnly.gate.problem?.message == "This connection is read-only. Tallhorn doesn't send writes to it.")
    #expect(readOnly.draft != nil)  // the form stays open and says why
    readOnly.cancelCreate()
    #expect(readOnly.gate.problem == nil)  // not left behind for the list's banner

    let (model, connector) = try await makeModel()
    model.gate.problem = Problem(title: "Couldn't drop the index", message: "The server refused.")
    model.beginCreate(draft("email"))
    #expect(model.gate.problem == nil)  // the list's problem isn't this index's
    connector.failWrites(with: Problem(title: "The server returned an error", message: "E11000 duplicate key error"))
    #expect(!(await model.submitDraft()))
    #expect(model.gate.problem?.message == "E11000 duplicate key error" && model.draft != nil)
}

@Test("read-only connections refuse index changes", .spec("IDX-02", "CONN-17"))
func readOnlyRefuses() async throws {
    let (model, connector) = try await makeModel(connection: ConnectionSafetyFlags(isReadOnly: true))
    model.beginCreate(draft("a"))
    #expect(!(await model.createIndex()))
    #expect(model.gate.problem != nil && connector.calls.indexWrites.isEmpty)
}

@Test("dropping always confirms, is typed on production, and never touches _id_", .spec("IDX-02"))
func dropIndex() async throws {
    let (model, connector) = try await makeModel()
    model.beginCreate(draft("a"))
    await model.createIndex()
    let index = try #require(model.indexes.value?.last)
    let idIndex = try #require(model.indexes.value?.first)
    #expect(model.canModify(index) && !model.canModify(idIndex))

    await model.drop(idIndex)
    #expect(model.gate.problem?.title == "The _id index can't be dropped")
    #expect(model.gate.pending == nil)

    await model.drop(index)
    #expect(model.gate.pending?.summary.title == "Drop index a_1")
    #expect(model.gate.pending?.summary.isDestructive == true)
    #expect(connector.calls.indexWrites.last != .drop("a_1"))
    #expect(await model.gate.confirm())
    #expect(connector.calls.indexWrites.last == .drop("a_1"))
    #expect(model.indexes.value?.map(\.name) == ["_id_"])

    let (production, _) = try await makeModel(connection: ConnectionSafetyFlags(environment: .production))
    await production.drop(index)
    #expect(production.gate.pending?.requiredTyping == "a_1")
}

@Test("hiding and unhiding confirm, then refresh; no-ops and _id_ are refused", .spec("IDX-02"))
func hideIndex() async throws {
    let (model, connector) = try await makeModel()
    model.beginCreate(draft("a"))
    await model.createIndex()
    var index = try #require(model.indexes.value?.last)

    await model.setHidden(true, for: index)
    #expect(model.gate.pending?.summary.title == "Hide index a_1")
    #expect(await model.gate.confirm())
    index = try #require(model.indexes.value?.last)
    #expect(index.isHidden && IndexesModel.flags(index) == ["hidden"])
    #expect(connector.calls.indexWrites.last == .setHidden("a_1", true))

    let writes = connector.calls.indexWrites.count
    await model.setHidden(true, for: index)  // already hidden
    #expect(model.gate.pending == nil && connector.calls.indexWrites.count == writes)

    await model.setHidden(false, for: index)
    #expect(model.gate.pending?.summary.title == "Unhide index a_1")
    #expect(await model.gate.confirm())
    #expect(model.indexes.value?.last?.isHidden == false)

    await model.setHidden(true, for: try #require(model.indexes.value?.first))
    #expect(model.gate.problem?.title == "The _id index can't be hidden")
}

// MARK: - Presentation

private let sample: [IndexInfo] = [
    IndexInfo(name: "status_1", keys: ["status": 1], sizeBytes: 2_000, usageCount: 5),
    IndexInfo(name: "_id_", keys: ["_id": 1], sizeBytes: 8_000, usageCount: nil),
    IndexInfo(name: "a_1", keys: ["a": 1], sizeBytes: nil, usageCount: 90),
    IndexInfo(name: "b_1", keys: ["b": 1], sizeBytes: 2_000, usageCount: 5),
]

@Test("sorting by name keeps _id_ first; size and usage put unknown values last", .spec("IDX-01"))
func sorting() async throws {
    func names(_ key: IndexesModel.SortKey, _ ascending: Bool) -> [String] {
        IndexesModel.sorted(sample, by: key, ascending: ascending).map(\.name)
    }
    #expect(names(.name, true) == ["_id_", "a_1", "b_1", "status_1"])
    #expect(names(.name, false) == ["_id_", "status_1", "b_1", "a_1"])
    #expect(names(.size, true) == ["b_1", "status_1", "_id_", "a_1"])
    #expect(names(.size, false) == ["_id_", "b_1", "status_1", "a_1"])
    #expect(names(.usage, false) == ["a_1", "b_1", "status_1", "_id_"])
    #expect(IndexesModel.SortKey.allCases.map(\.title) == ["Name", "Size", "Usage"])

    let (model, _) = try await makeModel()
    model.beginCreate(draft("z"))
    await model.createIndex()
    model.sortKey = .name
    model.sortAscending = false
    #expect(model.sortedIndexes.map(\.name) == ["_id_", "z_1"])
}

@Test("sizes, usage and flags read like the rest of macOS", .spec("IDX-01"))
func formatting() throws {
    #expect(IndexesModel.sizeText(12_300_000) == ByteFormat.string(12_300_000))
    #expect(IndexesModel.sizeText(655_000).hasSuffix(" KB"))  // as the overviews write it, not "kB"
    #expect(IndexesModel.sizeText(nil) == "—")

    let now = Date(timeIntervalSince1970: 1_000_000)
    var index = IndexInfo(
        name: "a_1", keys: ["a": 1], usageCount: 1_234, usageSince: now.addingTimeInterval(-3 * 86_400))
    #expect(IndexesModel.usageText(index, now: now, locale: en) == "1,234 since 3 days ago")
    // An index created this moment (or by a server whose clock runs ahead) never reads "since in 0 seconds".
    index.usageSince = now
    #expect(IndexesModel.usageText(index, now: now, locale: en) == "1,234 since just now")
    index.usageSince = now.addingTimeInterval(5)
    #expect(IndexesModel.usageText(index, now: now, locale: en) == "1,234 since just now")
    index.usageSince = nil
    #expect(IndexesModel.usageText(index, now: now, locale: en) == "1,234")
    index.usageCount = nil
    #expect(IndexesModel.usageText(index, now: now, locale: en) == "—")

    let all = IndexInfo(
        name: "x", keys: ["a": 1], isUnique: true, isSparse: true, partialFilter: ["a": 1], expireAfterSeconds: 3_600,
        isHidden: true)
    #expect(IndexesModel.flags(all) == ["unique", "sparse", "partial", "TTL 1h", "hidden"])
    #expect(IndexesModel.flags(sample[0]).isEmpty)
    #expect(IndexesModel.ttlText(0) == "0s")
    #expect(IndexesModel.ttlText(90) == "90s")
    #expect(IndexesModel.ttlText(120) == "2m")
    #expect(IndexesModel.ttlText(7_200) == "2h")
    #expect(IndexesModel.ttlText(172_800) == "2d")
}

@Test("the Create Index form switches to JSON and back; invalid JSON stays open and creates nothing", .spec("IDX-02"))
func createIndexFromJSON() async throws {
    let (model, connector) = try await makeModel()
    model.beginCreate(draft("status", name: "by_status"))
    #expect(model.setDraftJSONMode(true))
    let json = try #require(model.draftJSON)
    #expect(json.contains("status") && json.contains("by_status"))

    model.draftJSON = "{ keys: "
    #expect(!model.setDraftJSONMode(false))
    #expect(model.draftJSON != nil && model.draftJSONError?.isEmpty == false)
    #expect(!(await model.submitDraft()))
    #expect(connector.calls.indexWrites.isEmpty)

    model.draftJSON = "{ keys: { total: -1 }, options: { name: 'by_total' } }"
    #expect(await model.submitDraft())
    #expect(model.draftJSON == nil && model.draftJSONError == nil && model.draft == nil)
    #expect(connector.calls.indexWrites == [.create(keys: ["total": .int32(-1)], options: ["name": "by_total"])])

    // Without a draft, JSON mode starts from an empty spec; leaving form mode that isn't JSON is a no-op.
    model.cancelCreate()
    #expect(model.setDraftJSONMode(false))
    #expect(model.setDraftJSONMode(true))
    #expect(model.draftJSON == "{ keys: {} }")
    model.beginCreate()
    #expect(model.draftJSON == nil)
}

@Test("a TTL that isn't whole seconds keeps the form from switching to JSON, where it would vanish", .spec("IDX-02"))
func invalidTTLStaysInTheForm() async throws {
    let (model, _) = try await makeModel()
    model.beginCreate(draft("createdAt"))
    model.draft?.expireAfterSecondsText = "30d"
    #expect(!model.setDraftJSONMode(true))
    #expect(model.draftIssues.map(\.field) == [.ttl])
    model.draft?.expireAfterSecondsText = "86400"
    #expect(model.setDraftJSONMode(true))
    #expect(model.draftJSON?.contains("86400") == true)
}
