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

// Saved queries belong to connection UUIDs, so these tests use UUID-shaped connection ids.
private let reader = "0B150000-0000-4000-8000-000000000001"
private let other = "0B150000-0000-4000-8000-000000000002"
private let shower = "0B150000-0000-4000-8000-000000000003"
private let production = "0B150000-0000-4000-8000-000000000004"

private let connections: [AgentConnection] = [
    AgentConnection(id: reader, name: "Reader", level: .read, isConnected: true),
    AgentConnection(id: other, name: "Other", level: .read, isConnected: true),
    AgentConnection(id: shower, name: "Show", level: .showInApp),
    AgentConnection(id: production, name: "prod-cluster", level: .readWrite, isProduction: true),
    AgentConnection(id: "c_blocked", name: "Blocked", level: .blocked),
]

private func fixture(presenter: TestPresenter = TestPresenter()) throws -> Fixture {
    try Fixture(connections: connections, presenter: presenter)
}

private func uuid(_ string: String) throws -> UUID { try #require(UUID(uuidString: string)) }

private func save(_ fixture: Fixture, _ name: String, on connection: String = reader, text: String) async throws
    -> SavedQuery
{
    let query = SavedQuery(
        name: name,
        scope: .collection(connectionID: try uuid(connection), namespace: Seed.shop), text: text)
    try await fixture.savedQueries.save(query)
    return query
}

@Test("save_query stores a collection query from the text's collection, or a global one", .spec("QRY-05", "QRY-09"))
func saveQueryTool() async throws {
    let fixture = try fixture()
    let saved = await fixture.call(
        "save_query",
        [
            "connection": .string(reader), "database": "shop", "name": " Active users ", "folder": "Ops",
            "text": "db.users.find({ status: \"active\" })",
        ])
    #expect(!saved.isError, "\(saved.text)")
    #expect(saved["scope"] == "collection")
    #expect(saved["name"] == "Active users")
    let stored = try #require(try await fixture.savedQueries.all().first { $0.name == "Active users" })
    #expect(stored.scope == .collection(connectionID: try uuid(reader), namespace: Seed.shop))
    #expect(stored.folder == "Ops")

    let global = await fixture.call(
        "save_query",
        [
            "connection": .string(reader), "database": "shop", "name": "Paid", "text": "{ status: \"paid\" }",
            "global": true,
        ])
    #expect(global["scope"] == "global")

    let noCollection = await fixture.call(
        "save_query", ["connection": .string(reader), "database": "shop", "name": "X", "text": "{}"])
    #expect(noCollection.code == "invalid_argument")
    let write = await fixture.call(
        "save_query",
        ["connection": .string(reader), "database": "shop", "name": "X", "text": "db.users.deleteMany({})"])
    #expect(write.code == "invalid_argument")
    #expect(write.text.contains("deleteMany() writes data"))
    let writingPipeline = await fixture.call(
        "save_query",
        [
            "connection": .string(reader), "database": "shop", "name": "Monthly revenue",
            "text": "db.orders.aggregate([{ $match: {} }, { $out: \"orders\" }])", "global": true,
        ])
    #expect(writingPipeline.code == "invalid_argument")
    #expect(writingPipeline.text.contains("writes to a collection"))
    let blank = await fixture.call(
        "save_query", ["connection": .string(reader), "database": "shop", "name": "  ", "text": "db.users.find()"])
    #expect(blank.code == "invalid_argument")
}

@Test("list_saved_queries shows global queries and visible connections' queries, scrubbed", .spec("QRY-05"))
func listSavedQueriesTool() async throws {
    let fixture = try fixture()
    _ = try await save(fixture, "Login", text: "db.users.find({ password: \"hunter2\" })")
    _ = try await save(fixture, "Elsewhere", on: other, text: "db.users.find()")
    _ = try await save(fixture, "Hidden", on: "0B150000-0000-4000-8000-0000000000FF", text: "db.users.find()")

    let all = await fixture.call("list_saved_queries")
    #expect(!all.isError, "\(all.text)")
    let names = Set(all["queries"]?.arrayValue?.compactMap { $0["name"]?.stringValue } ?? [])
    #expect(names == ["All", "Login", "Elsewhere"])
    #expect(!all.text.contains("hunter2"))
    #expect(!(all.structured?.jsonText.contains("hunter2") ?? true))

    let filtered = await fixture.call("list_saved_queries", ["connection": .string(reader), "search": "login"])
    #expect(filtered["queries"]?.arrayValue?.compactMap { $0["name"]?.stringValue } == ["Login"])
    let wrongCollection = await fixture.call("list_saved_queries", ["collection": "orders", "search": "login"])
    #expect(wrongCollection["queries"]?.arrayValue?.isEmpty == true)
}

@Test("run_saved_query runs through the same policy as find, with redaction", .spec("QRY-05", "MCP-03"))
func runSavedQueryTool() async throws {
    let fixture = try fixture()
    let active = try await save(fixture, "Active", text: "db.users.find({ status: \"active\" }).sort({ _id: 1 })")
    let result = await fixture.call(
        "run_saved_query", ["connection": .string(reader), "id": .string(active.id.uuidString)])
    #expect(!result.isError, "\(result.text)")
    let documents = try #require(result["documents"]?.arrayValue)
    #expect(documents.compactMap { $0["_id"] } == [1, 3])
    #expect(documents.first?["password"] == "[redacted]")
    #expect(!result.text.contains("hunter2"))

    let count = try await save(fixture, "Count", text: "db.users.countDocuments({})")
    let counted = await fixture.call(
        "run_saved_query", ["connection": .string(reader), "id": .string(count.id.uuidString)])
    #expect(counted["count"] == 3)

    // A global query runs on the collection it's given.
    let global = await fixture.call(
        "run_saved_query",
        [
            "connection": .string(reader), "id": .string(Fixture.globalQueryID.uuidString), "database": "shop",
            "collection": "users",
        ])
    #expect(global["returned"] == 3)
    let noCollection = await fixture.call(
        "run_saved_query",
        ["connection": .string(reader), "id": .string(Fixture.globalQueryID.uuidString), "database": "shop"])
    #expect(noCollection.code == "invalid_argument")
}

@Test("run_saved_query refuses other connections' queries, oracles and writing pipelines", .spec("QRY-05", "MCP-34"))
func runSavedQueryRefusals() async throws {
    let fixture = try fixture()
    let theirs = try await save(fixture, "Theirs", on: other, text: "db.users.find()")
    let wrong = await fixture.call(
        "run_saved_query", ["connection": .string(reader), "id": .string(theirs.id.uuidString)])
    #expect(wrong.code == "not_found")
    let missing = await fixture.call("run_saved_query", ["connection": .string(reader), "id": "nope"])
    #expect(missing.code == "not_found")

    let oracle = try await save(fixture, "Oracle", text: "db.users.find({ password: \"hunter2\" })")
    let refused = await fixture.call(
        "run_saved_query", ["connection": .string(reader), "id": .string(oracle.id.uuidString)])
    #expect(refused.isError)
    #expect(!refused.text.contains("hunter2"))

    let script = try await save(fixture, "Script", text: "db.users.find({ $where: \"sleep(1)\" })")
    #expect(
        (await fixture.call("run_saved_query", ["connection": .string(reader), "id": .string(script.id.uuidString)]))
            .isError)

    let out = try await save(fixture, "Out", text: "db.users.aggregate([{ $out: \"copy\" }])")
    #expect(
        (await fixture.call("run_saved_query", ["connection": .string(reader), "id": .string(out.id.uuidString)]))
            .isError)

    // show_in_app can't read data at all.
    let show = try await save(fixture, "Show", on: shower, text: "db.users.find()")
    #expect(
        (await fixture.call("run_saved_query", ["connection": .string(shower), "id": .string(show.id.uuidString)]))
            .isError)
    #expect(fixture.app.calls.isEmpty)
}

@Test("open_query_in_builder shows text or a saved query to the user; data never returns", .spec("QRY-09", "MCP-37"))
func openQueryInBuilderTool() async throws {
    let fixture = try fixture()
    let opened = await fixture.call(
        "open_query_in_builder",
        ["connection": .string(shower), "database": "shop", "text": "db.users.find({ status: \"active\" })"])
    #expect(!opened.isError, "\(opened.text)")
    #expect(opened["executed"] == false)
    #expect(opened["data_returned"] == false)
    #expect(opened["count"] == .null)
    let call = try #require(fixture.app.calls.last)
    #expect(call.name == "openQueryBuilder")
    #expect(call.execute == false)
    #expect(call.text == "db.users.find({ status: \"active\" })")

    let ran = await fixture.call(
        "open_query_in_builder",
        ["connection": .string(shower), "database": "shop", "collection": "users", "text": "{}", "run": true])
    #expect(ran["executed"] == true)
    #expect(ran["count"] == "10–99")  // show_in_app sees only a bucket
    #expect(ran["duration_ms"] == 12)

    let saved = try await save(fixture, "Mine", on: shower, text: "db.users.find()")
    let byID = await fixture.call(
        "open_query_in_builder",
        ["connection": .string(shower), "database": "shop", "id": .string(saved.id.uuidString)])
    #expect(!byID.isError, "\(byID.text)")
    #expect(fixture.app.calls.last?.text == "db.users.find()")

    let theirs = try await save(fixture, "Theirs", on: other, text: "db.users.find()")
    let wrong = await fixture.call(
        "open_query_in_builder",
        ["connection": .string(shower), "database": "shop", "id": .string(theirs.id.uuidString)])
    #expect(wrong.code == "not_found")
    let nothing = await fixture.call("open_query_in_builder", ["connection": .string(shower), "database": "shop"])
    #expect(nothing.code == "invalid_argument")
    let write = await fixture.call(
        "open_query_in_builder",
        ["connection": .string(shower), "database": "shop", "text": "db.users.drop()"])
    #expect(write.code == "invalid_argument")
    let blocked = await fixture.call(
        "open_query_in_builder", ["connection": "c_blocked", "database": "shop", "text": "db.users.find()"])
    #expect(blocked.isError)
}

@Test(
    "a collection's saved query opens on its own collection, wherever the call points", .spec("QRY-09", "MCP-36"))
func openSavedQueryStaysOnItsCollection() async throws {
    let fixture = try fixture()
    // The policy checks the saved query's collection, so that's the only one it may run on: not system.users, and
    // not another database.
    let saved = try await save(fixture, "Keys", on: shower, text: "{ \"credentials.x\": { $regex: \"^A\" } }")
    let redirected = await fixture.call(
        "open_query_in_builder",
        [
            "connection": .string(shower), "database": "admin", "collection": "system.users",
            "id": .string(saved.id.uuidString), "run": true,
        ])
    #expect(!redirected.isError, "\(redirected.text)")
    let call = try #require(fixture.app.calls.last)
    #expect(call.name == "openQueryBuilder" && call.namespace == Seed.shop)
}

@Test("running a query in the builder on production asks once per session", .spec("QRY-09", "MCP-37"))
func openQueryInBuilderProduction() async throws {
    let presenter = TestPresenter(answer: .allowForSession)
    let fixture = try fixture(presenter: presenter)
    let open: [String: JSONValue] = [
        "connection": .string(production), "database": "shop", "text": "db.users.find()",
    ]
    #expect(!(await fixture.call("open_query_in_builder", open)).isError)
    #expect(presenter.presented.isEmpty)  // showing without running never asks
    var run = open
    run["run"] = true
    #expect(!(await fixture.call("open_query_in_builder", run)).isError)
    #expect(presenter.presented.count == 1)
    #expect(presenter.presented.first?.title == "Allow Claude Code to run queries in Tallhorn on prod-cluster?")
    #expect(!(await fixture.call("open_query_in_builder", run)).isError)
    #expect(presenter.presented.count == 1)

    let denied = try Fixture(connections: connections, presenter: TestPresenter(answer: .deny))
    let refused = await denied.call("open_query_in_builder", run)
    #expect(refused.isError)
    #expect(denied.app.calls.isEmpty)
}

@Test("every query tool call is audited once")
func queryToolsAudited() async throws {
    let fixture = try fixture()
    _ = await fixture.call("list_saved_queries")
    _ = await fixture.call(
        "save_query", ["connection": .string(reader), "database": "shop", "name": "A", "text": "db.users.find()"])
    _ = await fixture.call("run_saved_query", ["connection": .string(reader), "id": "nope"])
    let records = try await fixture.audit()
    #expect(records.map(\.tool) == ["list_saved_queries", "save_query", "run_saved_query"])
}

@Test("saved scripts are listed without their text, and agents can't open or run them", .spec("QRY-10", "QRY-05"))
func savedScriptsStayInBison() async throws {
    let fixture = try fixture()
    let script = try await save(
        fixture, "Nightly", text: "const key = 'sk_live_abc';\ndb.users.updateMany({}, { $set: { key } })")
    let listed = await fixture.call("list_saved_queries", ["search": "nightly"])
    let entry = try #require(listed["queries"]?.arrayValue?.first)
    #expect(entry["kind"] == "script" && entry["text"] == .null)
    #expect(!(listed.structured?.jsonText.contains("sk_live") ?? true))
    let query = try await save(fixture, "Paid", text: "db.users.find({ status: \"paid\" })")
    let paid = await fixture.call("list_saved_queries", ["search": "paid"])
    #expect(paid["queries"]?.arrayValue?.first?["kind"] == "query")
    #expect(paid["queries"]?.arrayValue?.first?["text"] == .string(query.text))

    for tool in ["run_saved_query", "open_query_in_builder"] {
        let refused = await fixture.call(
            tool, ["connection": .string(reader), "database": "shop", "id": .string(script.id.uuidString)])
        #expect(refused.code == "invalid_argument")
        #expect(refused.text.contains("script") && !refused.text.contains("sk_live"))
    }
    #expect(fixture.app.calls.isEmpty)
}

@Test("open_query_in_builder won't run a pipeline that writes", .spec("QRY-09", "MCP-31"))
func openQueryInBuilderRefusesWrites() async throws {
    let fixture = try fixture()
    let refused = await fixture.call(
        "open_query_in_builder",
        [
            "connection": .string(shower), "database": "shop", "text": "db.users.aggregate([{ $out: \"copy\" }])",
            "run": true,
        ])
    #expect(refused.code == "invalid_argument")
    #expect(!refused.text.contains("script"))
    #expect(fixture.app.calls.isEmpty)
}
