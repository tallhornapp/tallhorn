import BSONCore
import BisonDomain
import BisonTestSupport
import Foundation
import MCPCore
import MCPPolicy
import MCPWire
import SuiteTestSupport
import Testing

@testable import BisonMCP

private func with(_ base: [String: JSONValue], _ extra: [String: JSONValue]) -> [String: JSONValue] {
    base.merging(extra) { $1 }
}

/// A connection whose agents may use only `shop` (MCP-02).
private let listed = AgentConnection(
    id: "c_list", name: "Listed", level: .readWrite, isConnected: true, allowedDatabases: ["shop"])

// MARK: - MCP-35: open_query_in_builder counts are throttled (M1)

@Test("running a filtered query in the Query Builder counts towards the filtered-count limit", .spec("MCP-35"))
func queryBuilderRunsAreThrottled() async throws {
    let fixture = try Fixture()
    let run: [String: JSONValue] = [
        "connection": "c_show", "database": "shop", "text": "db.users.find({ status: 'active' })", "run": true,
        "activate": false,
    ]
    for _ in 0..<BisonPolicyEngine<TestClock>.filteredCountsPerMinute {
        let result = await fixture.call("open_query_in_builder", run)
        #expect(!result.isError, "\(result.text)")
    }
    let limited = await fixture.call("open_query_in_builder", run)
    #expect(limited.code == "limit_exceeded")
    // It's the same budget as count's, and showing without running, or an unfiltered run, reveals nothing.
    #expect(
        await fixture.call(
            "count",
            [
                "connection": "c_show", "database": "shop", "collection": "users",
                "filter": ["status": "active"],
            ]
        ).code == "limit_exceeded")
    #expect(!(await fixture.call("open_query_in_builder", with(run, ["run": false]))).isError)
    #expect(!(await fixture.call("open_query_in_builder", with(run, ["text": "db.users.find({})"]))).isError)
    let distinct = try QueryStatementParser.parse("db.users.distinct('plan', { status: 'active' })")
    #expect(
        BisonPolicyEngine<TestClock>.revealsFilteredCount(
            "open_query_in_builder", distinct.operation(database: "shop", collection: "users"),
            ToolArguments(["run": true])))
}

// MARK: - MCP-36: list_indexes and system collections (M3)

@Test("list_indexes refuses system collections, like every other tool that reads a collection", .spec("MCP-36"))
func listIndexesRefusesSystemCollections() async throws {
    let fixture = try Fixture()
    let refused = await fixture.call(
        "list_indexes", ["connection": "c_read", "database": "admin", "collection": "system.users"])
    #expect(refused.code == "invalid_argument", "\(refused.text)")
    let views = await fixture.call(
        "list_indexes", ["connection": "c_show", "database": "shop", "collection": "system.views"])
    #expect(views.code == "invalid_argument")
    let allowed = await fixture.call(
        "list_indexes", ["connection": "c_read", "database": "shop", "collection": "users"])
    #expect(!allowed.isError, "\(allowed.text)")
}

// MARK: - MCP-25: a write is pinned to its own approval (M4)

private let writer: [String: JSONValue] = ["connection": "c_rw", "database": "shop", "collection": "users"]
private let flagActive = with(
    writer, ["filter": ["status": "active"], "update": ["$set": ["flag": true]], "multi": true])

private func activeUsers(_ count: Int, prefix: String) -> [BSONDocument] {
    (0..<count).map { ["_id": .string("\(prefix)\($0)"), "status": "active"] }
}

@Test("an approved write is pinned to the count its own prompt showed, never to a denied prompt's", .spec("MCP-25"))
func writesArePinnedToTheirOwnApproval() async throws {
    let presenter = TestPresenter(answer: nil)
    let fixture = try Fixture(presenter: presenter)
    let client = try await fixture.directory.client(for: "c_rw")
    // 10 active users; the user denies updating them all.
    _ = try await client.insert(activeUsers(8, prefix: "a"), into: Seed.shop)
    let denied = Task { await fixture.call("update_documents", flagActive) }
    await presenter.waitForPrompts(1)
    #expect(presenter.presented.last?.impact == "About 10 documents")
    presenter.answerPending(.deny)
    #expect(await denied.value.code == "user_rejected")

    // Back to 2. The user approves "about 2", and 3 more match by the time it runs.
    _ = try await client.delete(
        ["_id": ["$in": .array(BSONDocument(array: (0..<8).map { .string("a\($0)") }))]],
        in: Seed.shop, multi: true)
    let approved = Task { await fixture.call("update_documents", flagActive, id: 2) }
    await presenter.waitForPrompts(2)
    #expect(presenter.presented.last?.impact == "About 2 documents")
    _ = try await client.insert(activeUsers(3, prefix: "b"), into: Seed.shop)
    presenter.answerPending(.allowOnce)
    let result = await approved.value
    // Pinned to the 2 the user saw: more match now, so nothing changes (the denied prompt's 10 doesn't count).
    #expect(result.code == "limit_exceeded", "\(result.text)")
    #expect(try await client.count(["flag": true], in: Seed.shop, maxTimeMS: 1_000) == 0)

    // Approved as shown, it runs.
    presenter.setAnswer(.allowOnce)
    let rerun = await fixture.call("update_documents", flagActive, id: 3)
    #expect(rerun["modified"] == 5, "\(rerun.text)")
}

// MARK: - Lists without a visible connection (L1)

@Test("with no connection visible to agents, saved queries and dashboards list nothing", .spec("MCP-01"))
func listsNeedAVisibleConnection() async throws {
    let fixture = try Fixture(connections: [AgentConnection(id: "c_blocked", name: "Blocked", level: .blocked)])
    fixture.app.setDashboards([AppDashboard(id: "D", title: "Secret plans", widgets: [])])
    let queries = await fixture.call("list_saved_queries")
    #expect(queries["queries"]?.arrayValue?.isEmpty == true, "\(queries.text)")
    let dashboards = await fixture.call("list_dashboards")
    #expect(dashboards["dashboards"]?.arrayValue?.isEmpty == true && !dashboards.text.contains("Secret"))
    #expect(await fixture.call("list_dashboards", ["id": "D"]).code == "not_found")
}

// MARK: - MCP-02 for every tool that runs a dashboard (LC1, LC9, LC10)

private func widget(_ id: String, database: String, query: String) -> AppDashboard.Widget {
    AppDashboard.Widget(
        DashboardWidget(
            id: id, title: id, kind: .table(TableSpec()),
            source: DataSource(connection: "Listed", database: database, query: query)),
        connectionID: "c_list")
}

/// Its widget's own database is allowed, but the widget looks up `local.oplog.rs`.
private let lookup = AppDashboard(
    id: "Lookup", title: "Lookup",
    widgets: [
        widget(
            "oplog", database: "shop",
            query: "db.users.aggregate([{ $lookup: { from: { db: 'local', coll: 'oplog.rs' }, as: 'o' } }])"),
        widget("fine", database: "shop", query: "db.users.find()"),
    ])

/// Its widget's own database isn't on the list.
private let admin = AppDashboard(
    id: "Admin", title: "Admin", widgets: [widget("users", database: "admin", query: "db.getCollection('x').find()")])

private func dashboardFixture(presenter: TestPresenter = TestPresenter()) throws -> Fixture {
    let fixture = try Fixture(connections: Fixture.defaultConnections + [listed], presenter: presenter)
    fixture.app.setDashboards([lookup, admin])
    return fixture
}

@Test(
    "no tool that shows a dashboard runs a widget reaching a database outside the list, $lookup included",
    .spec("MCP-02", "DSH-07"))
func dashboardsCheckEveryDatabaseTheyRun() async throws {
    let fixture = try dashboardFixture()
    let calls: [(String, [String: JSONValue])] = [
        ("open_dashboard", ["id": "Lookup", "activate": false]),
        ("save_dashboard", ["id": "Lookup", "title": "Renamed", "activate": false]),
        (
            "save_dashboard_widget",
            [
                "dashboard": "Lookup", "type": "text", "title": "Note", "text": "hi", "activate": false,
            ]
        ),
        ("remove_dashboard_widget", ["dashboard": "Lookup", "widget": "fine", "activate": false]),
    ]
    for (tool, arguments) in calls {
        let refused = await fixture.call(tool, arguments)
        #expect(refused.code == "denied", "\(tool): \(refused.text)")
        // The user's database isn't named back to the agent.
        #expect(!refused.text.contains("local"), "\(tool): \(refused.text)")
    }
    #expect(fixture.app.calls.isEmpty)
    // A new dashboard runs nothing of the user's.
    #expect(!(await fixture.call("save_dashboard", ["title": "Mine", "activate": false])).isError)
}

@Test("deleting a dashboard runs none of its widgets, so it isn't refused for them; it still asks", .spec("DSH-07"))
func deletingIgnoresWidgetDatabases() async throws {
    let presenter = TestPresenter(answer: .allowOnce)
    let fixture = try dashboardFixture(presenter: presenter)
    let deleted = await fixture.call("delete_dashboard", ["id": "Admin"])
    #expect(!deleted.isError, "\(deleted.text)")
    #expect(presenter.presented.count == 1 && presenter.presented.last?.subjectLabel == "Dashboard")
}

@Test("a refused widget names what the agent sent that's outside the list, not its allowed database", .spec("MCP-02"))
func widgetRefusalsNameTheRealTarget() async throws {
    let fixture = try dashboardFixture()
    let base: [String: JSONValue] = [
        "new_dashboard": "Team", "type": "table", "title": "T", "connection": "c_list", "database": "shop",
        "activate": false,
    ]
    let lookupOutside = await fixture.call(
        "save_dashboard_widget",
        with(base, ["query": "db.users.aggregate([{ $lookup: { from: { db: 'local', coll: 'x' }, as: 'o' } }])"]))
    #expect(lookupOutside.code == "denied")
    #expect(lookupOutside.text.contains("“local” isn't one of the databases"), "\(lookupOutside.text)")
    #expect(!lookupOutside.text.contains("“shop”"))
    let unresolved = await fixture.call(
        "save_dashboard_widget", with(base, ["query": "db.users.aggregate([{ $unionWith: 5 }])"]))
    #expect(
        unresolved.text.contains("$unionWith at pipeline[0].$unionWith names no fixed collection"), "\(unresolved.text)"
    )
    let ownDatabase = await fixture.call(
        "save_dashboard_widget", with(base, ["database": "admin", "query": "db.users.find()"]))
    #expect(ownDatabase.text.contains("“admin” isn't one of the databases"), "\(ownDatabase.text)")
}

// MARK: - A missing database is an argument error, not a denial (LC6)

@Test(
    "a missing database on a listed connection is invalid_argument, not a denial towards the lockout", .spec("MCP-24"))
func missingDatabaseIsAnArgumentError() async throws {
    let fixture = try Fixture(connections: Fixture.defaultConnections + [listed])
    // A global saved query needs `database`; a widget too.
    for _ in 0..<6 {
        let saved = await fixture.call(
            "run_saved_query", ["connection": "c_list", "id": .string(Fixture.globalQueryID.uuidString)])
        #expect(saved.code == "invalid_argument", "\(saved.text)")
    }
    let widget = await fixture.call(
        "save_dashboard_widget",
        ["new_dashboard": "T", "type": "table", "title": "T", "connection": "c_list", "query": "db.users.find()"])
    #expect(widget.code == "invalid_argument", "\(widget.text)")
    let empty = await fixture.call("find", ["connection": "c_list", "database": "", "collection": "users"])
    #expect(empty.code == "invalid_argument", "\(empty.text)")
    // None of it counted as a denial: the client isn't paused.
    #expect(fixture.lockedOut.value.isEmpty)
    #expect(!(await fixture.call("list_connections")).isError)
}

// MARK: - Scripts and statements (LC12, LC13)

@Test("aggregation keys and strings aren't script keywords; malformed queries get the parser's error", .spec("QRY-10"))
func scriptDetection() async throws {
    for text in [
        "db.orders.aggregate([{ $project: { band: { $cond: { if: { $gt: ['$n', 1] }, then: 'big', else: 'small' } } } }])",
        "db.orders.aggregate([{ $lookup: { from: 'users', let: { u: '$user' }, pipeline: [], as: 'u' } }])",
        "db.users.find({ note: 'return; print(this); var x' })",
        "db.users.find({ a: 1 });",
        "// for (let d of docs) print(d)\ndb.users.find()",
    ] {
        #expect(!QueryTools.looksLikeScript(text), "\(text)")
    }
    for text in ["print(1)", "db.a.find(); db.b.find()", "const a = 1\ndb.a.find()", "console.log(1)", "for (;;) {}"] {
        #expect(QueryTools.looksLikeScript(text), "\(text)")
    }
    let fixture = try Fixture()
    let malformed = await fixture.call(
        "open_query_in_builder",
        ["connection": "c_read", "database": "shop", "text": "db.orders.aggregate([{ $cond: { if: } }])"])
    #expect(malformed.code == "invalid_argument")
    #expect(malformed.text.contains("The query isn't valid") && !malformed.text.contains("This is a script"))
}

@Test("parser errors reach agents in English whatever the app's language", .spec("MCP-21"))
func parserErrorsAreEnglish() throws {
    let text = "db.users.find(\n  { a: }\n)"
    let error = try #require(
        { () -> QueryStatementError? in
            do throws(QueryStatementError) {
                _ = try QueryStatementParser.parse(text)
                return nil
            } catch {
                return error
            }
        }())
    #expect(QueryTools.agentMessage(error, in: text, englishUI: true) == error.message)
    let other = QueryTools.agentMessage(
        QueryStatementError(message: "Der Filter ist ungültig", offset: 21), in: text, englishUI: false)
    #expect(other.hasPrefix("check the syntax at line 2, column 7."), "\(other)")
    #expect(!other.contains("Filter ist"))
}

// MARK: - list_open_tabs with repeated connection ids (LC15)

@Test("list_open_tabs copes with two connections sharing an id")
func duplicateConnectionIDs() async throws {
    let twins = [
        AgentConnection(id: "c_twin", name: "One", level: .read),
        AgentConnection(id: "c_twin", name: "Two", level: .read),
    ]
    let tab = AppTab(id: "t", windowID: "w", connectionID: "c_twin", kind: "documents", title: "users")
    let fixture = try Fixture(connections: twins, tabs: [tab])
    let tabs = await fixture.call("list_open_tabs")
    #expect(tabs["tabs"]?.arrayValue?.count == 1, "\(tabs.text)")
}

// MARK: - close_tab asks before discarding unsaved work (H7)

@Test("closing a tab with unsaved work asks the user; a refusal keeps it open", .spec("MCP-37", "UI-03"))
func closeTabAsksFirst() async throws {
    let tabs = [
        AppTab(
            id: "t_dirty", windowID: "w", connectionID: "c_read", namespace: Seed.shop, kind: "documents",
            title: "users", hasUnsavedChanges: true),
        AppTab(
            id: "t_clean", windowID: "w", connectionID: "c_read", namespace: Seed.orders, kind: "documents", title: "o"),
    ]
    let presenter = TestPresenter(answer: .deny)
    let fixture = try Fixture(presenter: presenter, tabs: tabs)
    let refused = await fixture.call("close_tab", ["tab_id": "t_dirty"])
    #expect(refused.code == "user_rejected", "\(refused.text)")
    #expect(fixture.app.tabs.contains { $0.id == "t_dirty" })
    let prompt = try #require(presenter.presented.last)
    #expect(prompt.title == "Allow Claude Code to close “users” and discard your unsaved changes?")
    #expect(prompt.location == "shop.users" && prompt.coalescingKey == nil && prompt.grantScope == nil)

    // Approving discards work: only the panel, whose Allow arms after a moment, may approve it, never a banner.
    #expect(prompt.isDestructive && !prompt.allowsNotificationApproval)

    presenter.setAnswer(.allowOnce)
    #expect(await fixture.call("close_tab", ["tab_id": "t_dirty"])["ok"] == true)
    #expect(!fixture.app.tabs.contains { $0.id == "t_dirty" })
    // A tab with nothing to lose closes without asking; focusing never asks.
    let asked = presenter.presented.count
    #expect(await fixture.call("close_tab", ["tab_id": "t_clean"])["ok"] == true)
    #expect(presenter.presented.count == asked)
}

// MARK: - DSH-07 for every tool that shows a dashboard (mcp-followup)

/// A dashboard with a note, and a widget on a connection agents can't see.
private let revenue = AppDashboard(
    id: "Revenue", title: "Revenue",
    widgets: [
        AppDashboard.Widget(DashboardWidget(id: "note", title: "Note", kind: .text("hi"), source: nil)),
        AppDashboard.Widget(
            DashboardWidget(
                id: "sales", title: "Sales", kind: .table(TableSpec()),
                source: DataSource(connection: "Blocked", database: "shop", query: "db.sales.find()")),
            connectionID: "c_blocked"),
    ])

@Test(
    "every tool that shows a dashboard needs show_in_app on each connection its widgets run on", .spec("DSH-07"))
func showingADashboardChecksEveryWidget() async throws {
    let fixture = try Fixture()
    fixture.app.setDashboards([revenue])
    let calls: [(String, [String: JSONValue])] = [
        ("open_dashboard", ["id": "Revenue", "activate": false]),
        ("save_dashboard", ["id": "Revenue", "refresh": "1m", "activate": false]),
        ("save_dashboard_widget", ["dashboard": "Revenue", "type": "text", "title": "Mine", "text": "x"]),
        ("save_dashboard_widget", ["dashboard": "Revenue", "widget": "note", "title": "Renamed"]),
        ("remove_dashboard_widget", ["dashboard": "Revenue", "widget": "note", "activate": false]),
    ]
    for (tool, arguments) in calls {
        let refused = await fixture.call(tool, arguments)
        #expect(refused.code == "denied", "\(tool): \(refused.text)")
        #expect(!refused.text.contains("Blocked"), "\(tool): \(refused.text)")
    }
    // Nothing was shown, run or saved.
    #expect(fixture.app.calls.isEmpty && fixture.app.addedWidgets.isEmpty)
    #expect(await fixture.app.dashboards().first?.refresh == .off)
}

@Test(
    "while agents see no connection, every dashboard answers like one that doesn't exist", .spec("DSH-07", "MCP-01"))
func dashboardsNeedAVisibleConnection() async throws {
    let fixture = try Fixture(connections: [AgentConnection(id: "c_blocked", name: "Blocked", level: .blocked)])
    let notes = AppDashboard(
        id: "Notes", title: "Notes",
        widgets: [AppDashboard.Widget(DashboardWidget(id: "n", title: "N", kind: .text("hi"), source: nil))])
    fixture.app.setDashboards([revenue, notes])
    for id in ["Revenue", "Notes", "Nope"] {
        let calls: [(String, [String: JSONValue])] = [
            ("open_dashboard", ["id": .string(id)]), ("save_dashboard", ["id": .string(id), "title": "T"]),
            ("save_dashboard_widget", ["dashboard": .string(id), "type": "text", "title": "T", "text": "x"]),
            ("remove_dashboard_widget", ["dashboard": .string(id), "widget": "n"]),
            ("delete_dashboard", ["id": .string(id)]),
        ]
        for (tool, arguments) in calls {
            let result = await fixture.call(tool, arguments)
            #expect(result.code == "not_found", "\(tool) \(id): \(result.text)")
            #expect(result.text == "not_found: No dashboard “\(id)”. Call list_dashboards.", "\(tool) \(id)")
        }
    }
    // Nor can one be created: its name, made unique, would tell which exist.
    let creations: [(String, [String: JSONValue])] = [
        ("save_dashboard", ["title": "Revenue"]),
        ("save_dashboard_widget", ["new_dashboard": "Revenue", "type": "text", "title": "T", "text": "x"]),
    ]
    for (tool, arguments) in creations {
        let refused = await fixture.call(tool, arguments)
        #expect(refused.code == "denied", "\(tool): \(refused.text)")
    }
    // Asking about dashboards isn't refused by policy, so it never adds up to a pause either.
    #expect(fixture.lockedOut.value.isEmpty && fixture.presenter.presented.isEmpty && fixture.app.calls.isEmpty)
}

@Test(
    "a dashboard the policy didn't find stays not found for the tool, even once its file arrives",
    .spec("DSH-07", "MCP-02"))
func dashboardsArrivingMidCallAreNotFound() async throws {
    let fixture = try Fixture()
    fixture.app.setDashboards([revenue])
    let calls: [(String, [String: JSONValue])] = [
        ("open_dashboard", ["id": "Revenue"]), ("save_dashboard", ["id": "Revenue", "title": "T"]),
        ("save_dashboard_widget", ["dashboard": "Revenue", "type": "text", "title": "T", "text": "x"]),
        ("remove_dashboard_widget", ["dashboard": "Revenue", "widget": "r"]),
        ("delete_dashboard", ["id": "Revenue"]),
    ]
    for (tool, arguments) in calls {
        // The policy looks before a synced file lands; the tool would find it after.
        fixture.app.hideDashboards(fromLookups: 1)
        let result = await fixture.call(tool, arguments)
        #expect(result.text == "not_found: No dashboard “Revenue”. Call list_dashboards.", "\(tool)")
    }
    // Nothing the policy didn't check was shown, changed or deleted, and nobody was asked.
    #expect(fixture.app.calls.isEmpty && fixture.app.addedWidgets.isEmpty && fixture.presenter.presented.isEmpty)
    #expect(await fixture.app.dashboards().map(\.id) == ["Revenue"])
}

@Test(
    "a widget never moves the user's widgets with its connection's name: only the connection the name means will do",
    .spec("DSH-02", "DSH-07", "MCP-02"))
func widgetsNeverMoveOtherWidgets() async throws {
    // Two connections share a name; on this Mac the dashboard's widget runs on the one without a list.
    let open = AgentConnection(id: "c_open", name: "Prod", level: .showInApp)
    let listed = AgentConnection(id: "c_listed", name: "Prod", level: .read, allowedDatabases: ["shop"])
    let fixture = try Fixture(connections: Fixture.defaultConnections + [open, listed])
    let ops = AppDashboard(
        id: "Ops", title: "Ops",
        widgets: [
            AppDashboard.Widget(
                DashboardWidget(
                    id: "audit", title: "Audit", kind: .table(TableSpec()),
                    source: DataSource(connection: "Prod", database: "admin", query: "db.log.find()")),
                connectionID: "c_open")
        ])
    fixture.app.setDashboards([ops])
    // A widget on the listed "Prod" would need "Prod" to mean that one here, which would move "audit" (admin) too.
    let moved = await fixture.call(
        "save_dashboard_widget",
        [
            "dashboard": "Ops", "connection": "c_listed", "database": "shop", "query": "db.users.find()",
            "type": "table", "title": "Users",
        ])
    #expect(moved.text == "denied: \(DashboardRefusal.nameMeansAnotherConnection("Prod"))", "\(moved.text)")
    #expect(!moved.text.contains("admin") && fixture.app.calls.isEmpty)
    // On the connection "Prod" means here it's fine: nothing moves.
    let stays = await fixture.call(
        "save_dashboard_widget",
        [
            "dashboard": "Ops", "connection": "c_open", "database": "shop", "query": "db.users.find()",
            "type": "table", "title": "Users",
        ])
    #expect(!stays.isError, "\(stays.text)")
}

/// The user's dashboard "HR": widgets on "Listed" (c_list, which lists only "shop") that use the database "hr", one
/// of them a pipeline that writes.
private func hrDashboard() -> AppDashboard {
    AppDashboard(
        id: "HR", title: "HR",
        widgets: [
            AppDashboard.Widget(
                DashboardWidget(
                    id: "pay", title: "Pay", kind: .table(TableSpec()),
                    source: DataSource(connection: "Listed", database: "hr", query: "db.pay.find()")),
                connectionID: "c_list"),
            AppDashboard.Widget(
                DashboardWidget(
                    id: "dump", title: "Dump", kind: .table(TableSpec()),
                    source: DataSource(
                        connection: "Listed", database: "hr", query: "db.pay.aggregate([{ $out: 'archive' }])")),
                connectionID: "c_list"),
        ])
}

private let hiddenDatabaseAnswer =
    "denied: This widget uses a database agents may not use on “Listed”. Ask the user to change it."

@Test(
    "a refused widget never names its own database back, even when the agent's query guesses it", .spec("MCP-02"))
func inheritedDatabaseIsNeverNamed() async throws {
    let fixture = try Fixture(connections: Fixture.defaultConnections + [listed])
    fixture.app.setDashboards([hrDashboard()])
    // The agent passes no database, so the widget keeps its own; a right guess and a wrong one read the same.
    var answers: [String] = []
    for guess in ["hr", "payroll"] {
        let lookup = "db.pay.aggregate([{ $lookup: { from: { db: '\(guess)', coll: 'x' }, as: 'o' } }])"
        let result = await fixture.call(
            "save_dashboard_widget", ["dashboard": "HR", "widget": "pay", "query": .string(lookup), "activate": false])
        #expect(result.code == "denied", "\(result.text)")
        answers.append(result.text)
    }
    #expect(answers == [hiddenDatabaseAnswer, hiddenDatabaseAnswer], "\(answers)")
    // A database the agent passed is its own to be told about.
    let passed = await fixture.call(
        "save_dashboard_widget", ["dashboard": "HR", "widget": "pay", "database": "hr", "activate": false])
    #expect(passed.text.contains("“hr” isn't one of the databases"), "\(passed.text)")
}

@Test(
    "a refused widget that writes doesn't name its own database either, in whatever form it names its target",
    .spec("MCP-02"))
func writingWidgetsDontNameTheirDatabase() async throws {
    let fixture = try Fixture(connections: Fixture.defaultConnections + [listed])
    fixture.app.setDashboards([hrDashboard()])
    // The refusal for writing would say where it writes ("$out → hr.z"): the database list is checked first.
    let writes = ["{ $out: 'z' }", "{ $merge: 'z' }", "{ $merge: { into: { coll: 'z' } } }", "{ $out: { coll: 'z' } }"]
    for stage in writes {
        let query = "db.pay.aggregate([\(stage)])"
        let result = await fixture.call(
            "save_dashboard_widget", ["dashboard": "HR", "widget": "pay", "query": .string(query), "activate": false])
        #expect(result.text == hiddenDatabaseAnswer, "\(stage): \(result.text)")
    }
    // Nor does retitling the user's own widget that writes.
    let retitle = await fixture.call(
        "save_dashboard_widget", ["dashboard": "HR", "widget": "dump", "title": "Dump 2", "activate": false])
    #expect(retitle.text == hiddenDatabaseAnswer, "\(retitle.text)")
}

// MARK: - MCP-35: show_document's answer is a filtered count

@Test("show_document's found counts towards the filtered-count limit at show_in_app", .spec("MCP-35"))
func showDocumentIsThrottled() async throws {
    let fixture = try Fixture()
    let show: [String: JSONValue] = [
        "connection": "c_show", "database": "shop", "collection": "users", "id": 1, "activate": false,
    ]
    for _ in 0..<BisonPolicyEngine<TestClock>.filteredCountsPerMinute {
        #expect(!(await fixture.call("show_document", show)).isError)
    }
    #expect(await fixture.call("show_document", show).code == "limit_exceeded")
    // At read level the documents themselves can be read: no limit.
    let read = show.merging(["connection": "c_read"]) { $1 }
    for _ in 0...BisonPolicyEngine<TestClock>.filteredCountsPerMinute {
        #expect(!(await fixture.call("show_document", read)).isError)
    }
}

// MARK: - The audit log redacts refused calls with the user's patterns

@Test("a refused call's arguments are redacted with the user's own patterns", .spec("MCP-40", "MCP-03"))
func refusedCallsAreRedactedLikeAllowedOnes() async throws {
    let fixture = try Fixture(
        settings: AgentSettings(agentsEnabled: true, redactionPatterns: ["email"]))
    let refused = await fixture.call(
        "find", ["connection": "c_blocked", "database": "shop", "collection": "users", "filter": ["email": "a@b.c"]])
    #expect(refused.code == "not_found")
    let arguments = try #require(try await fixture.audit().last?.arguments)
    #expect(!arguments.contains("a@b.c") && arguments.contains("[redacted]"), "\(arguments)")
}

@Test(
    "the audit log hides a build's filter values on redacted fields, and secrets in a query's text",
    .spec("MCP-40", "MCP-03"))
func auditHidesFilterValuesAndQueryText() async throws {
    let fixture = try Fixture()
    let filters: JSONValue = [
        ["field": "profile.ssn", "type": "oneOf", "values": ["123-45-6789"]],
        ["field": "ssn", "type": "between", "min": "100-00-0000", "max": "999-99-9999"],
        ["field": "plan", "type": "oneOf", "values": ["pro"]],
    ]
    _ = await fixture.call(
        "save_dashboard_widget",
        [
            "new_dashboard": "People", "connection": "c_show", "database": "shop", "collection": "users",
            "type": "table", "title": "People", "build": ["fields": ["name"], "filters": filters],
        ])
    _ = await fixture.call(
        "save_query", ["name": "Q", "text": "db.users.find({ password: 'hunter2' })", "database": "shop"])
    let logged = try await fixture.audit().compactMap(\.arguments).joined(separator: "\n")
    for secret in ["123-45-6789", "100-00-0000", "999-99-9999", "hunter2"] {
        #expect(!logged.contains(secret), "\(secret): \(logged)")
    }
    #expect(logged.contains(#""values":["pro"]"#), "\(logged)")
}

@Test(
    "the audit log hides values under dotted redacted keys, values compared with redacted fields, and text naming one",
    .spec("MCP-40", "MCP-03"))
func auditHidesValuesNextToRedactedFields() async throws {
    let fixture = try Fixture(settings: AgentSettings(agentsEnabled: true, redactionPatterns: ["email"]))
    let users: [String: JSONValue] = ["connection": "c_read", "database": "shop", "collection": "users"]
    let calls: [(String, [String: JSONValue])] = [
        ("find", users.merging(["filter": ["contact.email": "ann@example.com", "plan": "pro"]]) { $1 }),
        ("find", users.merging(["filter": ["$expr": ["$eq": ["$password", "hunter2"]]]]) { $1 }),
        ("find", users.merging(["filter": ["$expr": ["$in": ["$$ROOT.contact.email", ["bo@example.com"]]]]]) { $1 }),
        (
            "update_documents",
            users.merging([
                "connection": "c_rw", "filter": ["_id": 1], "update": ["$set": ["identity.ssn": "123-45-6789"]],
            ]) { $1 }
        ),
        (
            "save_query",
            ["name": "Q", "database": "shop", "text": "db.users.find({ $expr: { $eq: ['$password', 'sesame'] } })"]
        ),
    ]
    for (tool, arguments) in calls { _ = await fixture.call(tool, arguments) }
    let logged = try await fixture.audit().compactMap(\.arguments).joined(separator: "\n")
    for secret in ["ann@example.com", "hunter2", "bo@example.com", "123-45-6789", "sesame"] {
        #expect(!logged.contains(secret), "\(secret): \(logged)")
    }
    // What they referred to, and the rest of the filter, stay readable.
    #expect(logged.contains("$password") && logged.contains(#""plan":"pro""#), "\(logged)")
}
