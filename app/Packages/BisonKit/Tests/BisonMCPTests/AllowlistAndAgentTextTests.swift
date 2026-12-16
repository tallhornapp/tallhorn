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

private let listed = AgentConnection(
    id: "c_list", name: "Listed", level: .readWrite, isConnected: true, allowedDatabases: ["shop"])

private func fixture(_ connections: [AgentConnection] = Fixture.defaultConnections + [listed]) throws -> Fixture {
    try Fixture(connections: connections)
}

// MARK: - Database allowlist (MCP-02)

@Test("agents only see and use the databases on a connection's list", .spec("MCP-02"))
func allowlistLimitsDatabases() async throws {
    let fixture = try fixture()
    let databases = await fixture.call("list_databases", ["connection": "c_list"])
    #expect(databases["databases"]?.arrayValue?.compactMap { $0["name"]?.stringValue } == ["shop"])

    let allowed = await fixture.call(
        "find", ["connection": "c_list", "database": "shop", "collection": "users", "limit": 1])
    #expect(!allowed.isError, "\(allowed.text)")

    for (tool, arguments) in [
        ("find", ["database": "admin", "collection": "system.users"]),
        ("list_collections", ["database": "admin"]),
        ("open_collection", ["database": "admin", "collection": "system.users", "activate": false]),
    ] as [(String, [String: JSONValue])] {
        let refused = await fixture.call(tool, arguments.merging(["connection": "c_list"]) { $1 })
        #expect(refused.code == "denied", "\(tool): \(refused.text)")
        #expect(refused.text.contains("“admin” isn't one of the databases agents may use"))
    }
    // No list: every database, as before.
    let open = await fixture.call("list_databases", ["connection": "c_read"])
    #expect(open["databases"]?.arrayValue?.count == 2)
}

@Test("pipelines can't reach another database through $lookup, $graphLookup or $facet", .spec("MCP-02"))
func allowlistCoversPipelineTargets() async throws {
    let fixture = try fixture()
    let base: [String: JSONValue] = ["connection": "c_list", "database": "shop", "collection": "users"]
    let pipelines: [JSONValue] = [
        [["$lookup": ["from": ["db": "admin", "coll": "system.users"], "as": "x"]]],
        [["$facet": ["a": [["$graphLookup": ["from": ["db": "admin", "coll": "system.users"], "as": "y"]]]]]],
    ]
    for pipeline in pipelines {
        let refused = await fixture.call("aggregate", base.merging(["pipeline": pipeline]) { $1 })
        #expect(refused.code == "denied", "\(refused.text)")
    }
    let local = await fixture.call(
        "aggregate",
        base.merging([
            "pipeline": [["$lookup": ["from": "orders", "localField": "_id", "foreignField": "u", "as": "o"]]]
        ]) { $1 })
    #expect(!local.isError, "\(local.text)")
}

// MARK: - Agent-facing text

@Test("limits are stated in plain digits and English, whatever the Mac's locale", .spec("MCP-25"))
func agentTextIsPlain() async throws {
    let many = (0..<1_500).map { index -> BSONDocument in ["_id": .int32(Int32(index)), "status": "paid"] }
    let fixture = try Fixture(documents: [Seed.shop: many, Seed.orders: Seed.orderDocuments])
    let refused = await fixture.call(
        "delete_documents",
        ["connection": "c_rw", "database": "shop", "collection": "users", "filter": ["status": "paid"], "multi": true])
    #expect(refused.code == "limit_exceeded")
    // The count stops one past the limit, so it says only that more match.
    #expect(refused.text.contains("This would affect more than 1000 documents; agents are limited to 1000 per call."))
}

@Test("a script sent to open_query_in_builder is named as such", .spec("QRY-10", "MCP-22"))
func scriptsAreNamed() async throws {
    let fixture = try fixture()
    let refused = await fixture.call(
        "open_query_in_builder",
        ["connection": "c_read", "database": "shop", "text": "const a = 1;\ndb.users.find()", "run": true])
    #expect(refused.code == "invalid_argument")
    #expect(refused.text.contains("This is a script. Agents can run single queries only"))
    let typo = await fixture.call(
        "open_query_in_builder", ["connection": "c_read", "database": "shop", "text": "db.users.fnd()"])
    #expect(typo.text.contains("The query isn't valid"))
    #expect(QueryTools.looksLikeScript("print(1)") && QueryTools.looksLikeScript("db.a.find(); db.b.find()"))
    #expect(!QueryTools.looksLikeScript("db.users.find({ note: 'print this' })"))
}

@Test("one document is 'document' in the text agents read", .spec("MCP-33"))
func singularDocument() async throws {
    let fixture = try fixture()
    let one = await fixture.call(
        "find", ["connection": "c_read", "database": "shop", "collection": "users", "limit": 1])
    #expect(one.text.contains("\n1 document (Extended JSON"))
    let two = await fixture.call(
        "find", ["connection": "c_read", "database": "shop", "collection": "users", "limit": 2])
    #expect(two.text.contains("\n2 documents (Extended JSON"))
}

@Test("an upsert that matches nothing says it will insert one document", .spec("MCP-21"))
func upsertImpact() async throws {
    let fixture = try fixture()
    // A client that can upsert (the policy refuses upserts the client can't run before asking).
    try await fixture.stub("c_rw")
    _ = await fixture.call(
        "update_documents",
        [
            "connection": "c_rw", "database": "shop", "collection": "users", "filter": ["name": "Nobody"],
            "update": ["$set": ["x": 1]], "upsert": true,
        ])
    let prompt = try #require(fixture.presenter.presented.last)
    #expect(prompt.impact == "No documents match, so 1 document will be inserted")
    // The headline and the summary say it may insert, in the impact row's words.
    #expect(prompt.title == "Allow Claude Code to update or insert 1 document?")
    #expect(prompt.summary.hasSuffix(" · No documents match, so 1 document will be inserted"))
    #expect(BisonPolicyEngine<TestClock>.impact(3, upserts: true) == "About 3 documents")
    #expect(BisonPolicyEngine<TestClock>.impact(1, upserts: false) == "About 1 document")
}

// MARK: - Allowlist edges (security review)

private func adminWidgetDashboard() -> AppDashboard {
    AppDashboard(
        id: "Admin", title: "Admin",
        widgets: [
            AppDashboard.Widget(
                DashboardWidget(
                    id: "w", title: "Users", kind: .table(TableSpec()),
                    source: DataSource(connection: "Listed", database: "admin", query: "db.getCollection('x').find()")),
                connectionID: "c_list")
        ])
}

@Test("a selection in a database outside the list is reported as none", .spec("MCP-02"))
func selectionOutsideList() async throws {
    let fixture = try fixture()
    fixture.directory.update { $0.shareSelectedDocuments = true }
    fixture.app.setSelection(
        AppSelection(
            connectionID: "c_list", namespace: MongoNamespace(database: "admin", collection: "system.users"),
            queryText: "{ user: 'root' }", selectedIDs: [1], documents: [["_id": 1, "user": "root"]]))
    let hidden = await fixture.call("get_current_selection")
    #expect(hidden["selection"] == .null)
    #expect(!hidden.text.contains("root"))
    fixture.app.setSelection(AppSelection(connectionID: "c_list", namespace: Seed.shop, selectedIDs: [1]))
    #expect(await fixture.call("get_current_selection")["selection"] != .null)
}

@Test("system collections can't be opened in the app, and a selection in one is reported as none", .spec("MCP-36"))
func systemCollectionsStayOutOfTheApp() async throws {
    let fixture = try fixture()
    // c_read has no database list: only the system-collection rule stands in the way.
    let opened = await fixture.call(
        "open_collection",
        ["connection": "c_read", "database": "admin", "collection": "system.users", "activate": false])
    #expect(opened.isError && opened.text.contains("system"), "\(opened.text)")
    #expect(fixture.app.calls.isEmpty)

    fixture.directory.update { $0.shareSelectedDocuments = true }
    for namespace in [
        MongoNamespace(database: "admin", collection: "system.users"),
        MongoNamespace(database: "local", collection: "oplog.rs"),
    ] {
        fixture.app.setSelection(
            AppSelection(
                connectionID: "c_read", namespace: namespace, queryText: "{ user: 'root' }", selectedIDs: [1],
                documents: [["_id": 1, "user": "root"]]))
        let hidden = await fixture.call("get_current_selection")
        #expect(hidden["selection"] == .null && !hidden.text.contains("root"), "\(namespace)")
    }
}

@Test("dashboards with widgets outside the list show no source and can't be opened", .spec("MCP-02", "DSH-07"))
func dashboardsOutsideList() async throws {
    let fixture = try fixture()
    fixture.app.setDashboards([adminWidgetDashboard()])
    let detail = await fixture.call("list_dashboards", ["id": "Admin"])
    let widget = try #require(detail["dashboards"]?.arrayValue?.first?["widgets"]?.arrayValue?.first)
    #expect(widget["connection"] == .null && widget["database"] == nil && widget["query"] == nil)
    let open = await fixture.call("open_dashboard", ["id": "Admin", "activate": false])
    #expect(open.code == "denied")
    #expect(!open.text.contains("admin”"))
    // Changing the existing widget doesn't name the user's database back.
    let change = await fixture.call(
        "save_dashboard_widget", ["dashboard": "Admin", "widget": "w", "title": "Renamed", "activate": false])
    #expect(change.code == "denied" && !change.text.contains("“admin”"))
}

@Test("database names are compared byte for byte", .spec("MCP-02"))
func byteExactDatabaseNames() {
    let nfc = AgentConnection(id: "c", name: "C", level: .read, allowedDatabases: ["caf\u{E9}"])
    #expect(nfc.allows(database: "caf\u{E9}"))
    #expect(!nfc.allows(database: "cafe\u{301}"))
    #expect(AgentConnection(id: "o", name: "O", level: .read).allows(database: "anything"))
}

@Test("a cursor stops working once its database leaves the list", .spec("MCP-02"))
func cursorAfterListChange() async throws {
    let fixture = try fixture()
    let first = await fixture.call(
        "find", ["connection": "c_list", "database": "shop", "collection": "users", "limit": 1])
    let cursor = try #require(first["next_cursor"]?.stringValue)
    var shrunk = listed
    shrunk.allowedDatabases = ["other"]
    fixture.directory.setConnections(Fixture.defaultConnections + [shrunk])
    let more = await fixture.call("get_more", ["next_cursor": .string(cursor)])
    #expect(more.code == "denied")
}

@Test("tabs and saved queries in other databases aren't listed or reachable", .spec("MCP-02"))
func tabsAndSavedQueriesOutsideList() async throws {
    let tabs = [
        AppTab(
            id: "t_admin", windowID: "w", connectionID: "c_list",
            namespace: MongoNamespace(database: "admin", collection: "system.users"), kind: "documents", title: "a"),
        AppTab(
            id: "t_shop", windowID: "w", connectionID: "c_list", namespace: Seed.shop, kind: "documents", title: "s"),
    ]
    let fixture = try Fixture(connections: Fixture.defaultConnections + [listed], tabs: tabs)
    let listedTabs = await fixture.call("list_open_tabs")
    #expect(listedTabs["tabs"]?.arrayValue?.compactMap { $0["id"]?.stringValue } == ["t_shop"])
    #expect(await fixture.call("focus_tab", ["tab_id": "t_admin"]).code == "not_found")

    let id = try #require(UUID(uuidString: "0B150000-7E57-4C1A-B5E0-0000000001AA"))
    let hidden = SavedQuery(
        name: "Admin users",
        scope: .collection(connectionID: id, namespace: MongoNamespace(database: "admin", collection: "system.users")),
        text: "db.getCollection('system.users').find()")
    var connection = listed
    connection.id = id.uuidString
    fixture.directory.setConnections(Fixture.defaultConnections + [connection])
    try await fixture.savedQueries.save(hidden)
    let saved = await fixture.call("list_saved_queries", ["search": "Admin"])
    #expect(saved["queries"]?.arrayValue?.isEmpty == true)
    let run = await fixture.call(
        "run_saved_query", ["connection": .string(id.uuidString), "id": .string(hidden.id.uuidString)])
    #expect(run.code == "denied")
}

// QA F-M22-2: an agent's delete was approved with a plain Allow Once, unlike Bison's other destructive buttons.
@Test("an agent's delete asks as a destructive request; an insert doesn't", .spec("MCP-21"))
func destructiveWritesAreMarked() throws {
    let connection = AgentConnection(id: "c", name: "Prod", level: .readWrite, isProduction: true)
    let principal = Principal(clientName: "Claude Code", transport: "http")
    let ns = MongoNamespace(database: "shop", collection: "orders")
    func request(_ operation: DatabaseOperation) throws -> ConfirmationRequest {
        let decision = ConfirmationPolicy().decide(
            operation, connection: ConnectionSafetyFlags(environment: .production, agentLevel: .readWrite),
            actor: .agent(clientName: "Claude Code"))
        let summary: ConfirmationSummary
        switch decision {
        case .confirm(let s), .typedConfirm(let s, _): summary = s
        default: throw ConfirmationTestFailure()
        }
        return BisonPolicyEngine<ContinuousClock>.writeRequest(summary, connection: connection, principal: principal)
    }
    #expect(try request(.delete(ns, filter: ["status": "x"], multi: true)).isDestructive)
    #expect(try request(.delete(ns, filter: ["_id": 1], multi: false)).isDestructive)
    #expect(try !request(.insert(ns, documents: [["a": 1]])).isDestructive)
}

private struct ConfirmationTestFailure: Error {}
