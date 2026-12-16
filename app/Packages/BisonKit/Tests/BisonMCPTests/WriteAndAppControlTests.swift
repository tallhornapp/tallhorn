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

private let writer: [String: JSONValue] = ["connection": "c_rw", "database": "shop", "collection": "users"]

private func with(_ base: [String: JSONValue], _ extra: [String: JSONValue]) -> [String: JSONValue] {
    base.merging(extra) { $1 }
}

// MARK: - Writes (MCP-20…25)

@Test("writes wait for approval, then run; the prompt names the client, connection and affected count", .spec("MCP-21"))
func approvedWrites() async throws {
    let fixture = try Fixture()
    let update = await fixture.call(
        "update_documents",
        with(writer, ["filter": ["status": "active"], "update": ["$set": ["flag": true]], "multi": true]))
    #expect(!update.isError, "\(update.text)")
    #expect(update["matched"] == 2 && update["modified"] == 2)
    let prompt = try #require(fixture.presenter.presented.last)
    #expect(prompt.title == "Allow Claude Code to update 2 documents?")
    #expect(prompt.summary.contains("Claude Code 2.1 (unverified)"))
    #expect(prompt.summary.contains("Writer · shop.users · About 2 documents"))
    #expect(prompt.detail?.contains("updateMany") == true)
    #expect(prompt.grantScope == nil)
    #expect(prompt.subject == "Writer" && prompt.location == "shop.users" && prompt.impact == "About 2 documents")
    #expect(prompt.subjectTag == nil && prompt.coalescingKey == nil)

    let delete = await fixture.call("delete_documents", with(writer, ["filter": ["name": "Bob"]]))
    #expect(delete["deleted"] == 1)
    #expect(fixture.presenter.presented.last?.title == "Allow Claude Code to delete 1 document?")

    let insert = await fixture.call("insert_documents", with(writer, ["documents": [["name": "Dee"], "{\"_id\": 9}"]]))
    #expect(insert["inserted_count"] == 2)
    #expect(insert["inserted_ids"]?.arrayValue?.last == 9)
    let records = try await fixture.audit()
    #expect(records.map(\.decision) == [.confirmed, .confirmed, .confirmed])
    #expect(records.last?.itemCount == 2)
    #expect(records.last?.arguments?.contains("[omitted: 2 items]") == true)
}

@Test("rejections and timeouts fail closed and never write", .spec("MCP-22"))
func failClosed() async throws {
    let presenter = TestPresenter(answer: .deny)
    let fixture = try Fixture(presenter: presenter)
    let rejected = await fixture.call("delete_documents", with(writer, ["filter": ["name": "Ann"]]))
    #expect(rejected.code == "user_rejected")

    presenter.setAnswer(nil)
    async let pending = fixture.call("delete_documents", with(writer, ["filter": ["name": "Ann"]]), id: 2)
    await presenter.waitForPrompts(2)
    await fixture.clock.waitForSleepers()
    fixture.clock.advance(by: .seconds(120))
    let timedOut = await pending
    #expect(timedOut.code == "timeout")
    #expect(fixture.connector.calls.writes.isEmpty)
    let decisions = try await fixture.audit().map(\.decision)
    #expect(decisions == [.rejectedByUser, .timeout])
}

@Test("the confirmation setting skips prompts off production only", .spec("MCP-20", "MCP-04"))
func confirmationSetting() async throws {
    let fixture = try Fixture(settings: AgentSettings(agentsEnabled: true, confirmation: .onlyProduction))
    #expect(!(await fixture.call("insert_documents", with(writer, ["documents": [["a": 1]]]))).isError)
    #expect(fixture.presenter.presented.isEmpty)
    let prod = with(writer, ["connection": "c_prod_rw", "documents": [["a": 1]]])
    #expect(!(await fixture.call("insert_documents", prod)).isError)
    #expect(fixture.presenter.presented.count == 1)
    #expect(fixture.presenter.presented.first?.summary.contains("(Production)") == true)
    #expect(fixture.presenter.presented.first?.grantScope == nil)  // no timed grants on production
}

@Test("a 15-minute grant for inserts skips later insert prompts on that connection", .spec("MCP-21"))
func insertGrant() async throws {
    let presenter = TestPresenter(answer: .allowFor(.seconds(900)))
    let fixture = try Fixture(presenter: presenter)
    _ = await fixture.call("insert_documents", with(writer, ["documents": [["a": 1]]]))
    #expect(presenter.presented.first?.grantOptions == [.timed(.seconds(900))])
    _ = await fixture.call("insert_documents", with(writer, ["documents": [["a": 2]]]))
    #expect(presenter.presented.count == 1)
    _ = await fixture.call("delete_documents", with(writer, ["filter": ["a": 2]]))
    #expect(presenter.presented.count == 2)
    fixture.clock.advance(by: .seconds(901))
    _ = await fixture.call("insert_documents", with(writer, ["documents": [["a": 3]]]))
    #expect(presenter.presented.count == 3)
}

@Test(
    "unsafe writes are refused before any prompt", .spec("MCP-25"),
    arguments: [
        ("update_documents", ["filter": [:], "update": ["$set": ["a": 1]]], "invalid_argument"),
        (
            "update_documents", ["filter": ["$and": []], "update": ["$set": ["a": 1]], "multi": true],
            "invalid_argument"
        ),
        ("delete_documents", ["filter": ["_id": ["$exists": true]], "multi": true], "invalid_argument"),
        ("update_documents", ["filter": ["a": 1], "update": ["name": "replaced"]], "invalid_argument"),
        ("update_documents", ["filter": ["a": 1], "update": [["$set": ["a": 2]]]], "invalid_argument"),
        ("update_documents", ["filter": ["a": 1], "update": [:]], "invalid_argument"),
        ("update_documents", ["filter": ["$where": "1"], "update": ["$set": ["a": 1]]], "invalid_argument"),
        ("update_documents", ["filter": ["a": 1], "update": ["$set": ["copy": "$password"]]], "invalid_argument"),
        ("insert_documents", ["documents": []], "invalid_argument"),
        ("insert_documents", ["documents": ["{not json"]], "invalid_argument"),
    ] as [(String, [String: JSONValue], String)])
func unsafeWrites(tool: String, extra: [String: JSONValue], code: String) async throws {
    let fixture = try Fixture()
    let result = await fixture.call(tool, with(writer, extra))
    #expect(result.code == code, "\(result.text)")
    #expect(fixture.presenter.presented.isEmpty)
    #expect(fixture.connector.calls.writes.isEmpty)
}

@Test("more affected documents than the limit is limit_exceeded", .spec("MCP-25"))
func affectedLimit() async throws {
    let fixture = try Fixture(settings: AgentSettings(agentsEnabled: true, affectedDocumentLimit: 1))
    let orders = with(writer, ["collection": "orders"])
    let result = await fixture.call("delete_documents", with(orders, ["filter": ["status": "paid"], "multi": true]))
    #expect(result.code == "limit_exceeded")
    let single = await fixture.call("delete_documents", with(orders, ["filter": ["status": "paid"]]))
    #expect(single["deleted"] == 1)
}

@Test("a filter write whose count fails is refused, never run unbounded", .spec("MCP-25"))
func uncountedWritesFailClosed() async throws {
    let fixture = try Fixture(settings: AgentSettings(agentsEnabled: true, confirmation: .never))
    // The policy counts with an aggregation ($match, $limit, $group).
    fixture.connector.failAggregate(with: Problem(title: "count failed", message: "$near is not allowed in $match"))
    let orders = with(writer, ["collection": "orders"])
    let before = fixture.connector.documents(in: Seed.orders).count
    let result = await fixture.call("delete_documents", with(orders, ["filter": ["status": "paid"], "multi": true]))
    #expect(result.code == "limit_exceeded")
    #expect(fixture.connector.documents(in: Seed.orders).count == before)
}

@Test("multi-document writes touch only the documents matched when they run, up to the limit", .spec("MCP-25"))
func writesArePinnedToMatchedIDs() async throws {
    let fixture = try Fixture(settings: AgentSettings(agentsEnabled: true, confirmation: .never))
    let orders = with(writer, ["collection": "orders"])
    let paid = fixture.connector.documents(in: Seed.orders).filter { $0["status"] == "paid" }.count
    let result = await fixture.call(
        "update_documents",
        with(orders, ["filter": ["status": "paid"], "update": ["$set": ["flag": true]], "multi": true]))
    #expect(result["modified"] == .int(Int64(paid)))
    let deleted = await fixture.call("delete_documents", with(orders, ["filter": ["status": "paid"], "multi": true]))
    #expect(deleted["deleted"] == .int(Int64(paid)))
    #expect(fixture.connector.documents(in: Seed.orders).allSatisfy { $0["status"] != "paid" })
}

@Test("calls per credential are rate limited, and renaming the client doesn't reset it", .spec("MCP-24"))
func callRateLimit() async throws {
    let fixture = try Fixture(callsPerMinute: 2)
    #expect(await fixture.call("list_connections", [:]).code == nil)
    #expect(await fixture.call("list_connections", [:]).code == nil)
    #expect(await fixture.call("list_connections", [:]).code == "limit_exceeded")
    #expect(await fixture.call("list_connections", [:], client: "Renamed").code == "limit_exceeded")
    fixture.clock.advance(by: .seconds(61))
    #expect(await fixture.call("list_connections", [:]).code == nil)
}

@Test("a write whose matches grow while it waits for approval is refused, not widened", .spec("MCP-21", "MCP-25"))
func approvedCountIsEnforced() async throws {
    let presenter = TestPresenter(answer: nil)
    let fixture = try Fixture(presenter: presenter)
    let orders = with(writer, ["collection": "orders"])
    let paid = fixture.connector.documents(in: Seed.orders).filter { $0["status"] == "paid" }.count
    async let deletion = fixture.call("delete_documents", with(orders, ["filter": ["status": "paid"], "multi": true]))
    await presenter.waitForPrompts(1)
    #expect(presenter.presented.last?.impact == "About \(paid) documents")
    // More documents match by the time the user approves.
    let client = try await fixture.connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    _ = try await client.insert([["status": "paid"], ["status": "paid"]], into: Seed.orders)
    presenter.answerPending(.allowOnce)
    let result = await deletion
    #expect(result.code == "limit_exceeded")
    #expect(fixture.connector.documents(in: Seed.orders).filter { $0["status"] == "paid" }.count == paid + 2)
}

@Test("multi-document upserts are refused")
func multiUpsertRefused() async throws {
    let fixture = try Fixture()
    let result = await fixture.call(
        "update_documents",
        with(writer, ["filter": ["a": 1], "update": ["$set": ["b": 1]], "multi": true, "upsert": true]))
    #expect(result.code == "invalid_argument")
}

@Test("upsert works only on clients that support it")
func upserts() async throws {
    let fixture = try Fixture()
    let arguments = with(writer, ["filter": ["name": "Eve"], "update": ["$set": ["a": 1]], "upsert": true])
    #expect(await fixture.call("update_documents", arguments).code == "invalid_argument")
    // Refused before the user was asked to approve it.
    #expect(fixture.presenter.presented.isEmpty)
    try await fixture.stub("c_rw", upserted: .int32(77))
    let result = await fixture.call("update_documents", arguments)
    #expect(result["upserted_id"] == 77)
    #expect(try await fixture.audit().last?.itemCount == 1)
}

@Test("the denial lockout applies across tools after repeated refusals", .spec("MCP-24"))
func lockout() async throws {
    let fixture = try Fixture(presenter: TestPresenter(answer: .deny))
    for _ in 0..<6 { _ = await fixture.call("delete_documents", with(writer, ["filter": ["name": "Ann"]])) }
    #expect(fixture.lockedOut.value == ["Claude Code"])
    #expect(await fixture.call("list_connections").code == "limit_exceeded")
}

// MARK: - App control (MCP-37, MCP-38)

private let show: [String: JSONValue] = ["connection": "c_show", "database": "shop", "collection": "orders"]

@Test("show_query runs in Tallhorn and returns only a handle, a bucketed count and a plan", .spec("MCP-37", "MCP-38"))
func showQuery() async throws {
    let fixture = try Fixture()
    let result = await fixture.call(
        "show_query", with(show, ["find": ["filter": ["status": "failed"], "sort": [["status": 1], ["_id": -1]]]]))
    #expect(!result.isError, "\(result.text)")
    #expect(result["count"] == "10–99")
    #expect(result["executed"] == true)
    #expect(result["duration_ms"] == 48)
    #expect(result["plan"] == "IXSCAN {status: 1}")
    #expect(result["data_returned"] == false)
    #expect(result["link"] == "tallhorn://tab/t_1")
    #expect(result["activated"] == true)
    let call = try #require(fixture.app.calls.first)
    guard case .find(let query)? = call.query else {
        Issue.record("expected a find")
        return
    }
    #expect(query.sort?.keys == ["status", "_id"])
    #expect(query.maxTimeMS == 15_000)
    #expect(fixture.presenter.presented.isEmpty)

    let read = await fixture.call("show_query", with(show, ["connection": "c_read", "pipeline": []]))
    #expect(read["count"] == 42)
}

@Test(
    "running queries in Tallhorn on production asks once per session, or for a while for a stateless client",
    .spec("MCP-37"))
func productionRunGrant() async throws {
    let grant = BisonPolicyEngine<TestClock>.statelessRunQueriesGrant
    let presenter = TestPresenter(answer: .allowFor(grant))
    let fixture = try Fixture(presenter: presenter)
    let prod = with(show, ["connection": "c_prod", "find": [:]])
    #expect(!(await fixture.call("show_query", prod)).isError)
    let prompt = try #require(presenter.presented.first)
    #expect(prompt.title == "Allow Claude Code to run queries in Tallhorn on prod-cluster?")
    #expect(prompt.subjectTag == ConfirmationRequest.Tag("Production", tone: .critical))
    // A stateless client has no session to end: it's offered (and gets) a grant that runs out (M6).
    #expect(prompt.grantOptions == [.timed(grant)])
    #expect(prompt.summary.contains("Allowing covers this client for the next 15 minutes."))
    #expect(!(await fixture.call("show_explain", prod)).isError)
    #expect(
        !(await fixture.call("open_pipeline_in_builder", with(prod.filter { $0.key != "find" }, ["pipeline": []])))
            .isError)
    #expect(presenter.presented.count == 1)
    // Navigation and non-executing queries never ask.
    #expect(!(await fixture.call("show_query", with(prod, ["execute": false]))).isError)
    #expect(!(await fixture.call("open_collection", prod.filter { $0.key != "find" })).isError)
    #expect(presenter.presented.count == 1)
    // Another client sharing the token is asked for itself (M6), and so is another credential.
    _ = await fixture.call("show_query", prod, client: "Cursor")
    #expect(presenter.presented.count == 2)
    _ = await fixture.call("show_query", prod, client: "Cursor", credential: "token-2")
    #expect(presenter.presented.count == 3)
    // The grant runs out instead of lasting until Bison quits.
    fixture.clock.advance(by: grant)
    _ = await fixture.call("show_query", prod)
    #expect(presenter.presented.count == 4)
}

@Test("activation is throttled to one per 3 seconds and follows the setting", .spec("MCP-38"))
func activationThrottle() async throws {
    let fixture = try Fixture()
    let open = with(show, ["view": "aggregation"])
    #expect(await fixture.call("open_collection", open)["activated"] == true)
    #expect(await fixture.call("open_collection", open)["activated"] == false)
    fixture.clock.advance(by: .seconds(3))
    #expect(await fixture.call("open_collection", with(open, ["activate": false]))["activated"] == false)
    #expect(await fixture.call("open_collection", open)["activated"] == true)
    fixture.clock.advance(by: .seconds(3))
    fixture.directory.update { $0.bringToFront = false }
    #expect(await fixture.call("open_collection", open)["activated"] == false)
    fixture.app.setActivationSucceeds(false)
    fixture.clock.advance(by: .seconds(3))
    #expect(await fixture.call("open_collection", with(open, ["activate": true]))["activated"] == false)
    #expect(fixture.app.calls.map(\.activate) == [true, false, false, true, false, true])
}

@Test("the other app-control tools return handles and links")
func appControlTools() async throws {
    let fixture = try Fixture()
    let connection = await fixture.call("open_connection", ["connection": "c_show"])
    #expect(connection["connected"] == true)
    #expect(connection["link"]?.stringValue?.hasPrefix("tallhorn://open?connection=c_show") == true)

    let document = await fixture.call("show_document", with(show, ["id": ["$oid": "65f0c0ffee0000000000abcd"]]))
    #expect(document["found"] == true)
    let oracle = await fixture.call("show_document", with(show, ["id": ["$gte": ["$oid": "65f0c0ffee0000000000abcd"]]]))
    #expect(oracle.code == "invalid_argument")
    let explain = await fixture.call("show_explain", with(show, ["pipeline": [["$match": ["a": 1]]]]))
    #expect(explain["summary"] == "COLLSCAN")
    let builder = await fixture.call(
        "open_pipeline_in_builder", with(show, ["pipeline": #"[{"$sort": {"b": 1, "a": -1}}]"#]))
    #expect(builder["stage_count"] == 1)
    guard case .pipeline(let stages)? = fixture.app.calls.last?.query else {
        Issue.record("no pipeline")
        return
    }
    #expect(stages.first?["$sort"] == .document(["b": 1, "a": -1]))

    let tabs = await fixture.call("list_open_tabs")
    let ids = tabs["tabs"]?.arrayValue?.compactMap { $0["id"]?.stringValue } ?? []
    #expect(ids.count == 3)
    #expect(tabs.text.contains("untrusted-data"))
    #expect(await fixture.call("focus_tab", ["tab_id": .string(ids[0])])["ok"] == true)
    #expect(await fixture.call("close_tab", ["tab_id": .string(ids[0])])["ok"] == true)
    #expect(await fixture.call("focus_tab", ["tab_id": .string(ids[0])]).code == "not_found")
    #expect(await fixture.call("list_open_tabs")["tabs"]?.arrayValue?.count == 2)
    #expect(await fixture.call("show_query", show).code == "invalid_argument")
}

@Test("tabs on Blocked connections are invisible")
func blockedTabs() async throws {
    let fixture = try Fixture(tabs: [
        AppTab(id: "secret", windowID: "w", connectionID: "c_blocked", kind: "documents", title: "hidden"),
        AppTab(
            id: "open", windowID: "w", connectionID: "c_show", namespace: Seed.orders, kind: "documents", title: "o"),
    ])
    let tabs = await fixture.call("list_open_tabs")
    #expect(tabs["tabs"]?.arrayValue?.map { $0["id"] } == ["open"])
    #expect(await fixture.call("close_tab", ["tab_id": "secret"]).code == "not_found")
    #expect(fixture.app.calls.isEmpty)
}

@Test(
    "app errors map to tool error codes with scrubbed text",
    arguments: [
        (AppControlError.unavailable("No window at db.show.example.com"), "app_unavailable"),
        (.notFound("gone"), "not_found"),
        (.rejectedByUser("kept"), "user_rejected"),
        (.failed("query failed on 10.1.2.3:27017"), "query_failed"),
    ])
func appErrors(error: AppControlError, code: String) async throws {
    let fixture = try Fixture()
    fixture.app.fail(with: error)
    let result = await fixture.call("open_collection", show)
    #expect(result.code == code)
    #expect(!result.text.contains("example.com") && !result.text.contains("10.1.2.3"))
}

@Test("get_current_selection shares documents only at Read with sharing on, redacted")
func currentSelection() async throws {
    let fixture = try Fixture()
    #expect(await fixture.call("get_current_selection")["selection"] == .null)
    let selection = AppSelection(
        connectionID: "c_show", namespace: Seed.shop, queryText: "{status: 'active'}", selectedIDs: [1],
        documents: [Seed.users[0]])
    fixture.app.setSelection(selection)
    let show = await fixture.call("get_current_selection")
    #expect(show["selection"]?["selected_ids"] == [1])
    #expect(show["selection"]?["documents"] == nil)

    var read = selection
    read.connectionID = "c_read"
    fixture.app.setSelection(read)
    #expect(await fixture.call("get_current_selection")["selection"]?["documents"] == nil)
    fixture.directory.update { $0.shareSelectedDocuments = true }
    let shared = await fixture.call("get_current_selection")
    #expect(shared["selection"]?["documents"]?.arrayValue?.first?["password"] == "[redacted]")
    #expect(!shared.text.contains("hunter2"))
    #expect(shared.text.contains("untrusted-data"))

    read.connectionID = "c_blocked"
    fixture.app.setSelection(read)
    #expect(await fixture.call("get_current_selection")["selection"] == .null)
}

@Test("open_collection opens exactly the section asked for, and refuses one Tallhorn doesn't have", .spec("MCP-37"))
func openCollectionViews() async throws {
    let fixture = try Fixture()
    for view in ["documents", "aggregation", "indexes"] {
        let opened = await fixture.call("open_collection", with(show, ["view": .string(view), "activate": false]))
        #expect(!opened.isError, "\(view): \(opened.text)")
    }
    let schema = await fixture.call("open_collection", with(show, ["view": "schema", "activate": false]))
    #expect(schema.code == "invalid_argument")
    #expect(fixture.app.calls.count == 3)
}
