import BSONCore
import BisonDomain
import BisonTestSupport
import Foundation
import MCPCore
import MCPPolicy
import MCPWire
import SuiteCore
import SuiteTestSupport
import Testing

@testable import BisonMCP

// Agents never change or lose data beyond what the user approved: the gaps a data-integrity review found.

private let users: [String: JSONValue] = ["connection": "c_rw", "database": "shop", "collection": "users"]
private let orders: [String: JSONValue] = ["connection": "c_rw", "database": "shop", "collection": "orders"]
private let logs: [String: JSONValue] = ["connection": "c_rw", "database": "shop", "collection": "logs"]

private func with(_ base: [String: JSONValue], _ extra: [String: JSONValue]) -> [String: JSONValue] {
    base.merging(extra) { $1 }
}

/// Writes that don't ask the user (Settings ▸ Agents ▸ confirmation "Never").
private let unconfirmed = AgentSettings(agentsEnabled: true, confirmation: .never)

// MARK: - Filters that match everything (MCP-25)

@Test(
    "a write whose filter matches every document is refused, even when writes aren't confirmed", .spec("MCP-25"),
    arguments: [
        #"{"$alwaysTrue": 1}"#, #"{"$sampleRate": 1}"#, #"{"_id": {"$exists": "yes"}}"#, #"{"_id": {"$ne": null}}"#,
        #"{"_id": {"$gt": {"$minKey": 1}}}"#, #"{"$nor": [{"_id": {"$exists": false}}]}"#,
        #"{"$expr": {"$toBool": 1}}"#, #"{"$comment": "tidy up", "_id": {"$lte": {"$maxKey": 1}}}"#,
    ])
func serverWideFiltersAreRefused(filter: String) async throws {
    let fixture = try Fixture(settings: unconfirmed)
    let before = fixture.connector.documents(in: Seed.orders)
    let deleted = await fixture.call("delete_documents", with(orders, ["filter": .string(filter), "multi": true]))
    #expect(deleted.code == "invalid_argument", "\(filter): \(deleted.text)")
    #expect(deleted.text.contains("The filter matches every document in the collection."))
    let deletedOne = await fixture.call("delete_documents", with(orders, ["filter": .string(filter)]))
    #expect(deletedOne.code == "invalid_argument", "\(filter): \(deletedOne.text)")
    let updated = await fixture.call(
        "update_documents", with(orders, ["filter": .string(filter), "update": ["$set": ["x": 1]], "multi": true]))
    #expect(updated.code == "invalid_argument", "\(filter): \(updated.text)")
    // Nothing was counted, asked or written.
    #expect(fixture.connector.calls.writes.isEmpty && fixture.connector.calls.aggregates.isEmpty)
    #expect(fixture.presenter.presented.isEmpty)
    #expect(fixture.connector.documents(in: Seed.orders) == before)
}

// MARK: - Capped collections (MCP-21)

/// The seed catalog plus `shop.logs`, a capped collection.
private func cappedCatalog() -> InMemoryDatabaseConnector.Catalog {
    var capped = CollectionProperties()
    capped.isCapped = true
    capped.cappedSize = 4_096
    var catalog = Seed.catalog
    catalog["shop", default: []].append(CollectionInfo(name: "logs", properties: capped))
    return catalog
}

private let cappedWarning =
    "This is a capped collection: once it's full, each document inserted removes its oldest one for good."

@Test(
    "an insert into a capped collection always asks, as a destructive request that says the oldest documents go",
    .spec("MCP-21", "MCP-20"))
func cappedInsertsAsk() async throws {
    let fixture = try Fixture(settings: unconfirmed)
    fixture.connector.setCatalog(cappedCatalog())
    // An ordinary collection doesn't ask under "Never".
    #expect(!(await fixture.call("insert_documents", with(users, ["documents": [["a": 1]]]))).isError)
    #expect(fixture.presenter.presented.isEmpty)

    let inserted = await fixture.call("insert_documents", with(logs, ["documents": [["a": 1]]]))
    #expect(!inserted.isError, "\(inserted.text)")
    #expect(inserted["inserted_count"] == 1)
    let prompt = try #require(fixture.presenter.presented.first)
    #expect(fixture.presenter.presented.count == 1)
    #expect(prompt.title == "Allow Claude Code to insert 1 document?")
    #expect(prompt.isDestructive && prompt.coalescingKey == nil)
    #expect(prompt.grantScope == nil && prompt.grantOptions.isEmpty)
    #expect(prompt.summary == "Claude Code 2.1 (unverified) · Writer · shop.logs. \(cappedWarning)")
    // Production asked already; the prompt now says what the insert may remove too.
    let production = await fixture.call(
        "insert_documents", with(logs, ["connection": "c_prod_rw", "documents": [["a": 2]]]))
    #expect(!production.isError, "\(production.text)")
    let asked = try #require(fixture.presenter.presented.last)
    #expect(fixture.presenter.presented.count == 2)
    #expect(asked.isDestructive && asked.grantScope == nil && asked.summary.hasSuffix(cappedWarning))
}

@Test("a refused insert into a capped collection writes nothing", .spec("MCP-21", "MCP-22"))
func refusedCappedInsert() async throws {
    let fixture = try Fixture(settings: unconfirmed, presenter: TestPresenter(answer: .deny))
    fixture.connector.setCatalog(cappedCatalog())
    let refused = await fixture.call("insert_documents", with(logs, ["documents": [["a": 1]]]))
    #expect(refused.code == "user_rejected")
    #expect(fixture.connector.calls.writes.isEmpty)
}

@Test("an insert grant never covers a capped collection, and none is offered there", .spec("MCP-21"))
func cappedInsertsIgnoreGrants() async throws {
    let presenter = TestPresenter(answer: .allowFor(.seconds(900)))
    let fixture = try Fixture(presenter: presenter)
    fixture.connector.setCatalog(cappedCatalog())
    _ = await fixture.call("insert_documents", with(users, ["documents": [["a": 1]]]))
    #expect(presenter.presented.first?.grantOptions == [.timed(.seconds(900))])
    // The grant covers the next ordinary insert on the connection…
    #expect(!(await fixture.call("insert_documents", with(users, ["documents": [["a": 2]]]))).isError)
    #expect(presenter.presented.count == 1)
    // …but every insert into the capped collection asks again, and its answer grants nothing.
    for asked in 2...3 {
        let result = await fixture.call("insert_documents", with(logs, ["documents": [["a": 3]]]))
        #expect(!result.isError, "\(result.text)")
        #expect(presenter.presented.count == asked)
        #expect(presenter.presented.last?.grantScope == nil && presenter.presented.last?.grantOptions == [])
    }
    #expect(fixture.runtime.ledger.activeGrants.map(\.scope) == ["insert:c_rw"])
}

@Test("when Tallhorn can't tell whether a collection is capped, the insert asks with no grant", .spec("MCP-21"))
func uncheckedCappedInsertsAsk() async throws {
    let fixture = try Fixture(settings: unconfirmed)
    fixture.connector.failListCollections(with: Problem(title: "not authorized", message: "listCollections"))
    let result = await fixture.call("insert_documents", with(users, ["documents": [["a": 1]]]))
    #expect(!result.isError, "\(result.text)")
    let prompt = try #require(fixture.presenter.presented.first)
    #expect(prompt.isDestructive && prompt.grantScope == nil && prompt.grantOptions.isEmpty)
    #expect(
        prompt.summary.hasSuffix(
            "Tallhorn couldn't check whether this is a capped collection. If it is, each document inserted once it's "
                + "full removes its oldest one for good."))
}

// MARK: - Time limits (MCP-32)

@Test("agents' explains, lookups, counts and writes all carry the agents' time limit", .spec("MCP-32"))
func agentTimeLimits() async throws {
    let fixture = try Fixture(
        settings: AgentSettings(agentsEnabled: true, confirmation: .never, caps: ResultCaps(maxTimeMS: 4_321)))
    let calls: [(String, [String: JSONValue])] = [
        ("explain", with(orders, ["find": ["filter": ["status": "paid"]]])),
        ("list_collections", ["connection": "c_rw", "database": "shop"]),
        ("list_indexes", orders),
        ("insert_documents", with(orders, ["documents": [["status": "new"]]])),
        (
            "update_documents",
            with(orders, ["filter": ["status": "paid"], "update": ["$set": ["x": 1]], "multi": true])
        ),
        ("update_documents", with(orders, ["filter": ["_id": 1], "update": ["$set": ["x": 1]]])),
        ("delete_documents", with(orders, ["filter": ["status": "failed"], "multi": true])),
    ]
    for (tool, arguments) in calls {
        let result = await fixture.call(tool, arguments)
        #expect(!result.isError, "\(tool): \(result.text)")
    }
    let recorded = fixture.connector.calls
    #expect(recorded.explainTimeLimits == [4_321])
    #expect(recorded.writeTimeLimits == [4_321, 4_321, 4_321, 4_321])
    #expect(recorded.listIndexesTimeLimits == [4_321])
    // list_collections and its estimates, and the capped lookup before the insert.
    #expect(recorded.listCollectionsTimeLimits == [4_321, 4_321])
    #expect(!recorded.estimateTimeLimits.isEmpty && recorded.estimateTimeLimits.allSatisfy { $0 == 4_321 })
    // The counts before the writes (each multi-document one also counts its collection, to tell a write to every
    // document), and the _ids the multi-document ones were pinned to.
    #expect(recorded.aggregateOptions.map(\.maxTimeMS) == [4_321, 4_321, 4_321, 4_321, 4_321])
    #expect(!recorded.finds.isEmpty && recorded.finds.allSatisfy { $0.maxTimeMS == 4_321 })

    let stub = try await fixture.stub("c_rw", upserted: 5)
    let upserted = await fixture.call(
        "update_documents", with(orders, ["filter": ["_id": 999], "update": ["$set": ["x": 1]], "upsert": true]))
    #expect(upserted["upserted_id"] == 5, "\(upserted.text)")
    #expect(stub.upsertTimeLimits.value == [4_321])
}

// MARK: - The count before a write (MCP-25)

@Test("the count before a write stops one past the limit, and exactly the limit is allowed", .spec("MCP-25"))
func boundedCount() async throws {
    let fixture = try Fixture(
        settings: AgentSettings(agentsEnabled: true, confirmation: .never, affectedDocumentLimit: 60))
    // 60 of the 120 orders are paid.
    let paid = await fixture.call("delete_documents", with(orders, ["filter": ["status": "paid"], "multi": true]))
    #expect(paid["deleted"] == 60, "\(paid.text)")
    let counted: [BSONDocument] = [
        ["$match": ["status": "paid"]], ["$limit": .int64(61)], ["$group": ["_id": 1, "n": ["$sum": 1]]],
    ]
    // Then the collection, one past what matched: more there, so this isn't a write to every document.
    let collection: [BSONDocument] = [
        ["$match": [:]], ["$limit": .int64(61)], ["$group": ["_id": 1, "n": ["$sum": 1]]],
    ]
    #expect(fixture.connector.calls.aggregates == [counted, collection])
    // A single-document write needs to know only whether anything matches.
    #expect(!(await fixture.call("delete_documents", with(orders, ["filter": ["status": "failed"]]))).isError)
    #expect(fixture.connector.calls.aggregates.last?[1] == ["$limit": .int64(1)])
    // The driver's unbounded count isn't used.
    #expect(fixture.connector.calls.counts.isEmpty)
}

@Test("more matches than the limit are limit_exceeded, without counting them all", .spec("MCP-25"))
func overLimitIsRefused() async throws {
    let fixture = try Fixture(
        settings: AgentSettings(agentsEnabled: true, confirmation: .never, affectedDocumentLimit: 59))
    let refused = await fixture.call(
        "update_documents", with(orders, ["filter": ["status": "paid"], "update": ["$set": ["x": 1]], "multi": true]))
    #expect(refused.code == "limit_exceeded")
    #expect(
        refused.text == "limit_exceeded: This would affect more than 59 documents; agents are limited to 59 per call.")
    #expect(fixture.connector.calls.aggregates.first?[1] == ["$limit": .int64(60)])
    #expect(fixture.connector.calls.writes.isEmpty)
}

@Test("a count that comes back without a number is refused, never run unbounded", .spec("MCP-25"))
func unreadableCountFailsClosed() async throws {
    let fixture = try Fixture(settings: unconfirmed)
    try await fixture.stub("c_rw", aggregateResult: [["_id": 1, "n": "many"]])
    let refused = await fixture.call("delete_documents", with(orders, ["filter": ["status": "paid"], "multi": true]))
    #expect(refused.code == "limit_exceeded")
    #expect(fixture.connector.calls.writes.isEmpty)
    #expect(BisonPolicyEngine<TestClock>.integer(.double(12)) == 12)
    #expect(BisonPolicyEngine<TestClock>.integer(.double(1.5)) == nil)
    #expect(BisonPolicyEngine<TestClock>.integer(.int64(7)) == 7)
}

// MARK: - Upserts (MCP-21)

@Test("an upsert the connection can't run is refused before anyone is asked or anything is counted", .spec("MCP-21"))
func unsupportedUpsertIsRefusedFirst() async throws {
    let fixture = try Fixture()
    let refused = await fixture.call(
        "update_documents", with(users, ["filter": ["name": "Eve"], "update": ["$set": ["a": 1]], "upsert": true]))
    #expect(refused.code == "invalid_argument")
    #expect(refused.text.contains("`upsert` isn't available on this connection yet."))
    #expect(fixture.presenter.presented.isEmpty)
    #expect(fixture.connector.calls.aggregates.isEmpty && fixture.connector.calls.writes.isEmpty)
    #expect(try await fixture.audit().last?.decision == .deniedByPolicy)
}

// MARK: - Pinned writes (MCP-21, MCP-25)

@Test(
    "a multi-document write sends the agent's filter pinned to the _ids it counted, never the filter alone",
    .spec("MCP-21", "MCP-25"))
func pinnedFilterShape() async throws {
    let fixture = try Fixture(settings: unconfirmed)
    let paidIDs = fixture.connector.documents(in: Seed.orders).filter { $0["status"] == "paid" }.compactMap {
        $0["_id"]
    }
    #expect(paidIDs.count == 60)
    _ = await fixture.call(
        "update_documents",
        with(orders, ["filter": ["status": "paid"], "update": ["$set": ["flag": true]], "multi": true]))
    _ = await fixture.call("delete_documents", with(orders, ["filter": ["status": "paid"], "multi": true]))
    let pinned: BSONDocument = [
        "$and": .array(
            BSONDocument(array: [
                .document(["status": "paid"]), .document(["_id": ["$in": .array(BSONDocument(array: paidIDs))]]),
            ]))
    ]
    #expect(
        fixture.connector.calls.writes == [.update(pinned, ["$set": ["flag": true]]), .delete(pinned, multi: true)])
    // A single-document write touches one document at most, so it's sent as it is.
    _ = await fixture.call("delete_documents", with(orders, ["filter": ["status": "failed"]]))
    #expect(fixture.connector.calls.writes.last == .delete(["status": "failed"], multi: false))
}

// MARK: - Protected namespaces (MCP-36)

@Test(
    "writes to MongoDB's own databases and to system collections are refused before any count or prompt",
    .spec("MCP-36", "MCP-25"),
    arguments: [
        ("admin", "system.users"), ("local", "x"), ("config", "x"), ("LOCAL", "oplog.rs"), ("shop", "system.js"),
    ],
    ["insert_documents", "update_documents", "delete_documents"])
func protectedNamespaceWrites(namespace: (String, String), tool: String) async throws {
    let fixture = try Fixture()
    let extra: [String: JSONValue] =
        switch tool {
        case "insert_documents": ["documents": [["a": 1]]]
        case "update_documents": ["filter": ["a": 1], "update": ["$set": ["a": 2]], "multi": true]
        default: ["filter": ["a": 1], "multi": true]
        }
    let target: [String: JSONValue] = [
        "connection": "c_rw", "database": .string(namespace.0), "collection": .string(namespace.1),
    ]
    let refused = await fixture.call(tool, with(target, extra))
    #expect(["denied", "invalid_argument"].contains(refused.code), "\(refused.text)")
    let calls = fixture.connector.calls
    #expect(calls.connect == 0 && calls.aggregates.isEmpty && calls.counts.isEmpty && calls.finds.isEmpty)
    #expect(calls.listCollections.isEmpty && calls.writes.isEmpty)
    #expect(fixture.presenter.presented.isEmpty)
}

// MARK: - Dashboard names (DSH-07, MCP-36)

@Test(
    "a widget's database and collection are checked as the widget keeps them, trimmed", .spec("DSH-07", "MCP-36"),
    arguments: [
        ["database": "local\n", "collection": "oplog.rs"],
        ["database": " config", "collection": "shards"],
        ["database": "admin", "collection": " system.users"],
        ["database": "admin\t", "collection": "system.users\n"],
    ] as [[String: JSONValue]])
func trimmedWidgetNames(names: [String: JSONValue]) async throws {
    let fixture = try Fixture()
    let widget: [String: JSONValue] = [
        "new_dashboard": "Ops", "connection": "c_read", "query": "{}", "type": "table", "title": "Peek",
        "activate": false,
    ]
    let refused = await fixture.call("save_dashboard_widget", with(widget, names))
    #expect(refused.code == "invalid_argument", "\(names): \(refused.text)")
    #expect(refused.text.contains("Agents can't"), "\(refused.text)")
    #expect(fixture.app.addedWidgets.isEmpty && fixture.app.calls.isEmpty)
}

@Test("names with spaces around them are kept trimmed, and checked so", .spec("DSH-07"))
func trimmedWidgetNamesStillWork() async throws {
    let fixture = try Fixture()
    let added = await fixture.call(
        "save_dashboard_widget",
        [
            "new_dashboard": "Ops", "connection": "c_read", "database": " shop\n", "collection": "users ",
            "query": "{}", "type": "table", "title": "Users", "activate": false,
        ])
    #expect(!added.isError, "\(added.text)")
    let source = try #require(fixture.app.addedWidgets.last?.source)
    #expect(source.database == "shop" && source.collection == "users")
    #expect(BisonPolicyEngine<TestClock>.widgetOperation(ToolArguments(["database": " "]), existing: nil) == nil)
}

// MARK: - Lockouts (MCP-24)

/// Waits until `count` prompts are showing or queued.
private func waitForPending(_ fixture: Fixture, _ count: Int) async throws {
    while await fixture.runtime.broker.pendingCount < count {
        try Task.checkCancellation()
        await Task.yield()
    }
}

@Test(
    "a lockout withdraws the client's prompts still waiting, and only its own", .spec("MCP-24", "MCP-22"),
    .timeLimit(.minutes(3)))
func lockoutWithdrawsPrompts() async throws {
    let presenter = TestPresenter(answer: nil)
    let fixture = try Fixture(presenter: presenter)
    // Two deletes from this client wait (one shown, one queued), then one from another credential.
    async let shown = fixture.call("delete_documents", with(users, ["filter": ["name": "Ann"]]), id: 1)
    await presenter.waitForPrompts(1)
    async let queued = fixture.call("delete_documents", with(users, ["filter": ["name": "Bob"]]), id: 2)
    try await waitForPending(fixture, 2)
    async let other = fixture.call(
        "delete_documents", with(users, ["filter": ["name": "Cy"]]), id: 3, credential: "token-2")
    try await waitForPending(fixture, 3)

    // More than five refusals in a minute lock this client out.
    for index in 0..<6 {
        let refused = await fixture.call(
            "find", ["connection": "c_missing", "database": "shop", "collection": "users"], id: Int64(10 + index))
        #expect(refused.code == "not_found", "\(refused.text)")
    }
    // (Leaving here cancels the held calls, so a lockout that didn't happen fails fast.)
    try #require(fixture.lockedOut.value == ["Claude Code"])
    let (first, second) = await (shown, queued)
    for result in [first, second] {
        #expect(result.code == "limit_exceeded", "\(result.text)")
        #expect(result.text.contains("Too many requests from this client were denied."))
    }
    // The other credential's prompt is shown next, and runs when allowed.
    await presenter.waitForPrompts(2)
    #expect(presenter.presented.count == 2)
    presenter.answerPending(.allowOnce)
    #expect(await other["deleted"] == 1)
    #expect(fixture.connector.documents(in: Seed.shop).compactMap { $0["name"] } == ["Ann", "Bob"])
    #expect(await fixture.runtime.broker.pendingCount == 0)
    // One audit record each; the withdrawn ones read as the policy's refusal.
    let decisions = try await fixture.audit().filter { $0.tool == "delete_documents" }.map(\.decision)
    #expect(decisions.filter { $0 == .deniedByPolicy }.count == 2 && decisions.filter { $0 == .confirmed }.count == 1)
}

@Test(
    "a write whose client is locked out while Tallhorn counts its documents never asks", .spec("MCP-24"),
    .timeLimit(.minutes(3)))
func lockoutWhileCounting() async throws {
    let fixture = try Fixture()
    fixture.connector.holdNextAggregate()
    async let write = fixture.call("delete_documents", with(users, ["filter": ["name": "Ann"]]), id: 1)
    try await waitWhile { !fixture.connector.isHoldingAggregate }
    for index in 0..<6 {
        _ = await fixture.call(
            "find", ["connection": "c_missing", "database": "shop", "collection": "users"], id: Int64(10 + index))
    }
    try #require(fixture.lockedOut.value == ["Claude Code"])
    fixture.connector.releaseAggregate()
    let result = await write
    #expect(result.code == "limit_exceeded", "\(result.text)")
    #expect(fixture.presenter.presented.isEmpty && fixture.connector.calls.writes.isEmpty)
}

// MARK: - Whole-collection writes, from the data (MCP-25)

@Test(
    "a multi-document write whose filter matches the whole collection asks, whatever the setting",
    .spec("MCP-25"),
    arguments: [
        #"{"_id": {"$ne": ""}}"#, #"{"$or": [{"status": "paid"}, {"status": "failed"}]}"#,
        #"{"_id": {"$gte": 0}}"#,
    ])
func wholeCollectionWritesAsk(filter: String) async throws {
    let fixture = try Fixture(settings: unconfirmed, presenter: TestPresenter(answer: .deny))
    let before = fixture.connector.documents(in: Seed.orders)
    let deleted = await fixture.call("delete_documents", with(orders, ["filter": .string(filter), "multi": true]))
    #expect(deleted.code == "user_rejected", "\(filter): \(deleted.text)")
    let prompt = try #require(fixture.presenter.presented.last)
    #expect(prompt.summary.hasSuffix("The filter matches every document in the collection."))
    #expect(prompt.isDestructive && prompt.grantScope == nil)
    #expect(fixture.connector.calls.writes.isEmpty)
    #expect(fixture.connector.documents(in: Seed.orders) == before)
}

@Test("a multi-document write that leaves documents out runs unasked when writes aren't confirmed", .spec("MCP-25"))
func partialWritesDontAsk() async throws {
    let fixture = try Fixture(settings: unconfirmed)
    let deleted = await fixture.call("delete_documents", with(orders, ["filter": ["status": "paid"], "multi": true]))
    #expect(deleted.code == nil, "\(deleted.text)")
    #expect(fixture.presenter.presented.isEmpty)
    #expect(fixture.connector.documents(in: Seed.orders).count == 60)
}

@Test(
    "a single-document write counted at no documents is sent pinned to none, so a later match isn't touched",
    .spec("MCP-21", "MCP-25"))
func singleWriteCountedAtZeroTouchesNothing() async throws {
    let fixture = try Fixture(settings: unconfirmed)
    _ = await fixture.call("delete_documents", with(orders, ["filter": ["status": "refunded"]]))
    let none: BSONDocument = [
        "$and": .array(
            BSONDocument(array: [
                .document(["status": "refunded"]), .document(["_id": ["$in": .array(BSONDocument(array: []))]]),
            ]))
    ]
    #expect(fixture.connector.calls.writes.last == .delete(none, multi: false))
}

@Test("an upsert into a capped collection asks like an insert there, with no grant", .spec("MCP-21"))
func cappedUpsertsAsk() async throws {
    let fixture = try Fixture(settings: unconfirmed, presenter: TestPresenter(answer: .deny))
    fixture.connector.setCatalog(cappedCatalog())
    try await fixture.stub("c_rw", upserted: 7)
    let refused = await fixture.call(
        "update_documents", with(logs, ["filter": ["_id": "new"], "update": ["$set": ["a": 1]], "upsert": true]))
    #expect(refused.code == "user_rejected", "\(refused.text)")
    let asked = try #require(fixture.presenter.presented.last)
    #expect(asked.isDestructive && asked.grantScope == nil && asked.summary.hasSuffix(cappedWarning))
}
