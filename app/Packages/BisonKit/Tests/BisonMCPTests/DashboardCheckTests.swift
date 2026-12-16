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

// MARK: - A widget's connection is named by a name that already means it (DSH-02, DSH-07)

/// "Prod" for agents: show_in_app, only the "shop" database.
private let prod = AgentConnection(id: "c_prod_show", name: "Prod", level: .showInApp, allowedDatabases: ["shop"])
/// Another connection named "Prod", which agents can't see.
private let hiddenProd = AgentConnection(id: "c_prod_hidden", name: "Prod", level: .blocked)
/// The connection the user chose for the team's "Prod" widgets; it lets agents use every database.
private let chosen = AgentConnection(id: "c_chosen", name: "Prod (team)", level: .read)

/// "Ops", for the agent to change, and the team's "Team", whose widget names its connection "Prod" and runs on
/// `teamConnection` (nil: on none, the name being ambiguous here).
private func library(teamOn teamConnection: String?, database: String = "shop") -> [AppDashboard] {
    [
        AppDashboard(
            id: "Ops", title: "Ops",
            widgets: [AppDashboard.Widget(DashboardWidget(id: "n", title: "Notes", kind: .text("hi"), source: nil))]),
        AppDashboard(
            id: "Team", title: "Team",
            widgets: [
                AppDashboard.Widget(
                    DashboardWidget(
                        id: "t", title: "Log", kind: .table(TableSpec()),
                        source: DataSource(connection: "Prod", database: database, query: "db.log.find()")),
                    connectionID: teamConnection)
            ]),
    ]
}

private func libraryFixture(_ dashboards: [AppDashboard]) throws -> Fixture {
    let fixture = try Fixture(connections: Fixture.defaultConnections + [prod, hiddenProd, chosen])
    fixture.app.setDashboards(dashboards)
    return fixture
}

/// A table widget on "Prod" (named so in the file), added to "Ops" or to a new dashboard.
private func widgetOnProd(_ target: [String: JSONValue] = ["dashboard": "Ops"]) -> [String: JSONValue] {
    target.merging([
        "connection": "c_prod_show", "database": "shop", "query": "db.users.find()", "type": "table", "title": "Users",
        "activate": false,
    ]) { $1 }
}

/// The refusal, which names neither the other connection nor anything it holds.
private let nameRefusal = "denied: \(DashboardRefusal.nameMeansAnotherConnection("Prod"))"

@Test(
    "putting a widget on a connection whose name means a connection agents can't see here is refused",
    .spec("DSH-02", "DSH-07"))
func nameMeansAHiddenConnection() async throws {
    let fixture = try libraryFixture(library(teamOn: hiddenProd.id))
    for target: [String: JSONValue] in [["dashboard": "Ops"], ["new_dashboard": "Mine"]] {
        let refused = await fixture.call("save_dashboard_widget", widgetOnProd(target))
        #expect(refused.text == nameRefusal, "\(target): \(refused.text)")
        #expect(refused.text.contains("“Prod”") && !refused.text.contains(hiddenProd.id), "\(refused.text)")
    }
    // Nothing was shown, created or saved.
    #expect(fixture.app.calls.isEmpty && fixture.app.addedWidgets.isEmpty)
}

@Test(
    "putting a widget on a connection whose name means another one here is refused, whatever that one allows",
    .spec("DSH-02", "DSH-07", "MCP-02"))
func nameMeansAnotherConnection() async throws {
    // The team's widget reads "admin" on the connection the user chose; "Prod" lists only "shop".
    let fixture = try libraryFixture(library(teamOn: chosen.id, database: "admin"))
    let refused = await fixture.call("save_dashboard_widget", widgetOnProd())
    #expect(refused.text == nameRefusal, "\(refused.text)")
    #expect(!refused.text.contains("admin") && !refused.text.contains(chosen.name), "\(refused.text)")
    // Even when everything the other widget reads is allowed there: no other widget moves.
    let fine = try libraryFixture(library(teamOn: chosen.id))
    #expect(await fine.call("save_dashboard_widget", widgetOnProd()).text == nameRefusal)
    #expect(fixture.app.calls.isEmpty && fine.app.calls.isEmpty)
}

@Test(
    "putting a widget on a connection whose name means no single connection here is refused", .spec("DSH-02", "DSH-07"))
func nameMeansNoSingleConnection() async throws {
    let fixture = try libraryFixture(library(teamOn: nil))
    #expect(await fixture.call("save_dashboard_widget", widgetOnProd()).text == nameRefusal)
    #expect(fixture.app.calls.isEmpty)
}

@Test(
    "a name that comes to mean another connection between the policy check and the tool is refused by the app",
    .spec("DSH-02", "DSH-07"))
func nameChangedAfterThePolicy() async throws {
    let fixture = try libraryFixture(library(teamOn: prod.id))
    // The user picks another connection for "Prod" after the policy looked.
    fixture.app.changeDashboardsAfterNextLookup(to: library(teamOn: chosen.id))
    let refused = await fixture.call("save_dashboard_widget", widgetOnProd())
    #expect(refused.text == "app_unavailable: \(DashboardRefusal.nameMeansAnotherConnection("Prod"))")
    #expect(fixture.app.calls.isEmpty && fixture.app.addedWidgets.isEmpty)
}

@Test(
    "a widget whose connection's name means that connection here is saved; a note names no connection",
    .spec("DSH-02", "DSH-07"))
func nameMeansTheConnection() async throws {
    let fixture = try libraryFixture(library(teamOn: prod.id))
    let added = await fixture.call("save_dashboard_widget", widgetOnProd())
    #expect(!added.isError, "\(added.text)")
    #expect(fixture.app.addedWidgets.last?.source?.connection == "Prod")
    #expect(fixture.app.calls.last?.connectionID == prod.id)
    // A text widget runs on no connection: the name doesn't matter for it.
    let elsewhere = try libraryFixture(library(teamOn: hiddenProd.id))
    let note = await elsewhere.call(
        "save_dashboard_widget",
        ["dashboard": "Ops", "connection": "c_prod_show", "type": "text", "title": "Read me", "text": "hi"])
    #expect(!note.isError, "\(note.text)")
}

// MARK: - The tools act on the dashboard the policy checked (DSH-07)

/// "Reads" as the policy sees it, and as a pull changes it right after: its widget now reads "hr".
private let reads = AppDashboard(
    id: "Reads", title: "Reads",
    widgets: [
        AppDashboard.Widget(
            DashboardWidget(
                id: "r", title: "Users", kind: .table(TableSpec()),
                source: DataSource(connection: "Reader", database: "shop", query: "db.users.find()")),
            connectionID: "c_read")
    ])

private var pulled: AppDashboard {
    var dashboard = reads
    dashboard.widgets[0].widget.source?.database = "hr"
    return dashboard
}

@Test(
    "a dashboard that changes after the policy checked it isn't shown or changed", .spec("DSH-07", "MCP-02"),
    arguments: [
        ("open_dashboard", ["id": "Reads"]),
        ("save_dashboard", ["id": "Reads", "title": "Mine"]),
        ("save_dashboard_widget", ["dashboard": "Reads", "widget": "r", "title": "Mine"]),
        ("save_dashboard_widget", ["dashboard": "Reads", "type": "text", "title": "Note", "text": "hi"]),
        ("remove_dashboard_widget", ["dashboard": "Reads", "widget": "r"]),
    ] as [(String, [String: JSONValue])])
func changedDashboardsAreRefused(tool: String, arguments: [String: JSONValue]) async throws {
    let fixture = try Fixture()
    fixture.app.setDashboards([reads])
    // The policy's lookup sees "Reads" as it was; the file changes before the tool acts.
    fixture.app.changeDashboardsAfterNextLookup(to: [pulled])
    let result = await fixture.call(tool, arguments.merging(["activate": false]) { $1 })
    #expect(result.code == "app_unavailable", "\(result.text)")
    #expect(fixture.app.calls.isEmpty && fixture.app.addedWidgets.isEmpty)
    #expect(await fixture.app.dashboards() == [pulled])
}

// MARK: - A query an agent writes for production asks first (MCP-37)

/// "Ops": a note, a widget on the production connection "prod-cluster" (c_prod), and one on "Reader" (c_read).
private let prodOps = AppDashboard(
    id: "Ops", title: "Ops",
    widgets: [
        AppDashboard.Widget(DashboardWidget(id: "n", title: "Notes", kind: .text("hi"), source: nil)),
        AppDashboard.Widget(
            DashboardWidget(
                id: "p", title: "Paid", kind: .table(TableSpec()),
                source: DataSource(connection: "prod-cluster", database: "shop", query: "db.orders.find()")),
            connectionID: "c_prod"),
        AppDashboard.Widget(
            DashboardWidget(
                id: "r", title: "Users", kind: .table(TableSpec()),
                source: DataSource(connection: "Reader", database: "shop", query: "db.users.find()")),
            connectionID: "c_read"),
    ])

@Test(
    "a widget query an agent writes for production asks once per session, sharing show_query's grant",
    .spec("MCP-37", "DSH-07"))
func productionWidgetsAsk() async throws {
    let presenter = TestPresenter(answer: .deny)
    let fixture = try Fixture(presenter: presenter)
    fixture.app.setDashboards([prodOps])
    let add: [String: JSONValue] = [
        "dashboard": "Ops", "connection": "c_prod", "database": "shop", "query": "db.orders.countDocuments({})",
        "type": "metric", "title": "Orders", "activate": false,
    ]
    let calls: [[String: JSONValue]] = [
        add,
        // Moving a widget onto production, and changing a production widget's query, are queries there too.
        ["dashboard": "Ops", "widget": "r", "connection": "c_prod", "activate": false],
        ["dashboard": "Ops", "widget": "p", "query": "db.orders.find({ paid: true })", "activate": false],
    ]
    for arguments in calls {
        let refused = await fixture.call("save_dashboard_widget", arguments)
        #expect(refused.code == "user_rejected", "\(arguments): \(refused.text)")
    }
    #expect(fixture.app.calls.isEmpty && fixture.app.addedWidgets.isEmpty)
    let prompt = try #require(presenter.presented.first)
    #expect(prompt.title == "Allow Claude Code to run queries in Tallhorn on prod-cluster?")
    #expect(prompt.grantScope == "run-queries:c_prod" && prompt.location == "shop.orders")
    #expect(presenter.presented.count == 3)

    // Allowed for a while (a stateless client): its widget queries there, and show_query, don't ask again.
    presenter.setAnswer(.allowFor(BisonPolicyEngine<TestClock>.statelessRunQueriesGrant))
    for arguments in calls { #expect(!(await fixture.call("save_dashboard_widget", arguments)).isError) }
    let query: [String: JSONValue] = [
        "connection": "c_prod", "database": "shop", "collection": "orders", "find": [:], "activate": false,
    ]
    #expect(!(await fixture.call("show_query", query)).isError)
    #expect(presenter.presented.count == 4)
}

@Test(
    "on production, a widget's title, opening, removing and deleting don't ask to run queries",
    .spec("MCP-37", "DSH-05", "DSH-07"))
func productionDashboardsDontAskOtherwise() async throws {
    let presenter = TestPresenter(answer: .allowOnce)
    let fixture = try Fixture(presenter: presenter)
    fixture.app.setDashboards([prodOps])
    let calls: [(String, [String: JSONValue])] = [
        ("save_dashboard_widget", ["dashboard": "Ops", "widget": "p", "title": "Paid orders", "width": 4]),
        (
            "save_dashboard_widget",
            [
                "dashboard": "Ops", "connection": "c_read", "database": "shop", "query": "{}",
                "collection": "users", "type": "table", "title": "All",
            ]
        ),
        ("open_dashboard", ["id": "Ops"]),
        ("remove_dashboard_widget", ["dashboard": "Ops", "widget": "n"]),
    ]
    for (tool, arguments) in calls {
        let result = await fixture.call(tool, arguments.merging(["activate": false]) { $1 })
        #expect(!result.isError, "\(tool): \(result.text)")
    }
    #expect(presenter.presented.isEmpty)
    // Deleting asks only whether to delete.
    #expect(!(await fixture.call("delete_dashboard", ["id": "Ops"])).isError)
    #expect(presenter.presented.map(\.title) == ["Allow Claude Code to delete the dashboard “Ops”?"])
}

@Test(
    "deleting a dashboard shows one line per widget title, and spells out a file name that looks like another's",
    .spec("MCP-21", "DSH-07"))
func deletePromptResistsLookAlikes() async throws {
    let presenter = TestPresenter(answer: .deny)
    let fixture = try Fixture(presenter: presenter)
    let lookAlike = "R\u{0435}venue"  // Cyrillic е
    let note = { (title: String) in
        AppDashboard.Widget(DashboardWidget(id: "n", title: title, kind: .text("hi"), source: nil))
    }
    fixture.app.setDashboards([
        AppDashboard(id: "Revenue", title: "Revenue", widgets: [note("Totals")]),
        AppDashboard(
            id: lookAlike, title: lookAlike, widgets: [note("Scratch\nDelete scratch copy “Rеvenue” only")]),
    ])
    _ = await fixture.call("delete_dashboard", ["id": "Revenue"])
    let prompt = try #require(presenter.presented.first)
    #expect(prompt.location == "Revenue.dashboard.json")
    #expect(prompt.summary.contains("Another dashboard's file looks the same: “R‹U+0435›venue.dashboard.json”"))
    #expect(prompt.detail == "Widgets in this dashboard:\n• Totals")

    _ = await fixture.call("delete_dashboard", ["id": .string(lookAlike)])
    let second = try #require(presenter.presented.last)
    #expect(second.location == "R‹U+0435›venue.dashboard.json")
    #expect(second.detail == "Widgets in this dashboard:\n• Scratch Delete scratch copy “Rеvenue” only")
}

// MARK: - A widget whose name means no connection runs nowhere (DSH-02)

/// "Team", with a widget named for a connection this Mac doesn't have.
private let teams = AppDashboard(
    id: "Team", title: "Team",
    widgets: [
        AppDashboard.Widget(
            DashboardWidget(
                id: "t", title: "Log", kind: .table(TableSpec()),
                source: DataSource(connection: "Teammate's Prod", database: "shop", query: "db.log.find()")))
    ])

@Test(
    "what a widget whose name means no connection here reads isn't agents' to change, unless they put it on one",
    .spec("DSH-02", "DSH-07"),
    arguments: [
        ["query": "db.salaries.find()"], ["database": "hr"], ["collection": "pay"], ["limit": 5],
        ["build": ["dimension": ["field": "a"]]],
    ] as [[String: JSONValue]])
func widgetsThatRunNowhereKeepTheirSource(change: [String: JSONValue]) async throws {
    let fixture = try Fixture()
    fixture.app.setDashboards([teams])
    let widget: [String: JSONValue] = ["dashboard": "Team", "widget": "t", "activate": false]
    let refused = await fixture.call("save_dashboard_widget", widget.merging(change) { $1 })
    #expect(refused.text == "denied: \(DashboardRefusal.runsNowhere)", "\(refused.text)")
    #expect(fixture.app.calls.isEmpty)
    // Its title is the agent's to change, and so is putting it on a connection (where its query is checked).
    #expect(!(await fixture.call("save_dashboard_widget", widget.merging(["title": "Logs"]) { $1 })).isError)
    let moved = await fixture.call(
        "save_dashboard_widget", widget.merging(change.merging(["connection": "c_read"]) { $1 }) { $1 })
    #expect(!moved.isError || moved.code == "invalid_argument", "\(moved.text)")
    #expect(moved.code != "denied", "\(moved.text)")
}

// MARK: - show_document on production asks first (MCP-37)

@Test(
    "show_document on production asks once per session, like show_query, and shares its grant", .spec("MCP-37"))
func showDocumentOnProductionAsks() async throws {
    let presenter = TestPresenter(answer: .deny)
    let fixture = try Fixture(presenter: presenter)
    let document: [String: JSONValue] = [
        "connection": "c_prod", "database": "shop", "collection": "users", "id": 1, "activate": false,
    ]
    // It looks the _id up on the server: refused, nothing is looked up or opened.
    let refused = await fixture.call("show_document", document)
    #expect(refused.code == "user_rejected", "\(refused.text)")
    #expect(fixture.app.calls.isEmpty)
    let prompt = try #require(presenter.presented.last)
    #expect(prompt.title == "Allow Claude Code to run queries in Tallhorn on prod-cluster?")
    #expect(prompt.grantScope == "run-queries:c_prod" && prompt.location == "shop.users")

    // Allowed for a while (a stateless client), it and show_query don't ask again.
    let grant = BisonPolicyEngine<TestClock>.statelessRunQueriesGrant
    presenter.setAnswer(.allowFor(grant))
    #expect(await fixture.call("show_document", document)["found"] == true)
    #expect(!(await fixture.call("show_document", document)).isError)
    let query: [String: JSONValue] = [
        "connection": "c_prod", "database": "shop", "collection": "users", "find": [:], "activate": false,
    ]
    #expect(!(await fixture.call("show_query", query)).isError)
    #expect(presenter.presented.count == 2)
    #expect(fixture.app.calls.map(\.name) == ["showDocument", "showDocument", "showQuery"])
    // Off production nothing asks.
    _ = await fixture.call("show_document", document.merging(["connection": "c_read"]) { $1 })
    #expect(presenter.presented.count == 2)
}

@Test(
    "show_document with an id that's never looked up doesn't ask on production, or grant anything",
    .spec("MCP-37", "MCP-35"),
    arguments: [
        ["$gte": 1], ["$regularExpression": ["pattern": "^a", "options": ""]], [1, 2], ["$undefined": true],
        ["nested": ["$ne": 1]],
    ] as [JSONValue])
func inexactShowDocumentDoesntAsk(id: JSONValue) async throws {
    let presenter = TestPresenter(answer: .allowOnce)
    let fixture = try Fixture(presenter: presenter)
    _ = await fixture.call(
        "show_document",
        ["connection": "c_prod", "database": "shop", "collection": "users", "id": id, "activate": false])
    // The tool (operators) or the app (regexes, arrays, undefined) refuses it before any lookup.
    #expect(presenter.presented.isEmpty)
    #expect(!BisonPolicyEngine<TestClock>.isExactIdentifier(try ToolArguments(["id": id]).value("id")))
}
