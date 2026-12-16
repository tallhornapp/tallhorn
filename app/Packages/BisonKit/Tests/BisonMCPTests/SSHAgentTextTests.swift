import BisonDomain
import BisonTestSupport
import Foundation
import MCPCore
import MCPWire
import SuiteCore
import SuiteTestSupport
import Testing

@testable import BisonMCP

@Test(
    "a connection failure the app wrote for agents reaches them as it is, without the problem around it",
    .spec("MCP-36", "CONN-16"), .timeLimit(.minutes(3)))
func agentWrittenConnectFailure() async throws {
    let fixture = try Fixture()
    let sentence = "The SSH tunnel for “Writer” couldn't open. The user can see why in Tallhorn."
    fixture.connector.failConnect(with: ToolFailure(.appUnavailable, sentence))
    let result = await fixture.call(
        "count", ["connection": "c_rw", "database": "shop", "collection": "users", "filter": [:]])
    #expect(result.isError && result.text == "app_unavailable: \(sentence)")
    #expect(result.structured?["error"]?["message"]?.stringValue == sentence)

    // A problem is still described, scrubbed, after the connection's name.
    fixture.connector.failConnect(with: Problem(title: "Can't reach db.show.example.com", message: "Timed out."))
    let described = await fixture.call(
        "count", ["connection": "c_show", "database": "shop", "collection": "users", "filter": [:]])
    #expect(described.text.hasPrefix("app_unavailable: Tallhorn couldn't open “Show”: Can't reach [host]"))
}

@Test(
    "everything a call sets off in the app, from its policy's lookups to the tool, connects as the agent",
    .spec("CONN-16"), .timeLimit(.minutes(3)))
func toolsRunAsTheAgent() async throws {
    let tab = AppTab(
        id: "t_users", windowID: "w_1", connectionID: "c_read", namespace: Seed.shop, kind: "documents",
        title: "users", isActive: false)
    let fixture = try Fixture(tabs: [tab])
    let widget = DashboardWidget(
        id: "m", title: "Users", kind: .metric(MetricSpec()),
        source: DataSource(
            connection: "Reader", database: "shop", collection: "users", query: "db.users.countDocuments({})"))
    fixture.app.setDashboards([
        AppDashboard(id: "ops", title: "Ops", widgets: [AppDashboard.Widget(widget, connectionID: "c_read")])
    ])
    #expect(ConnectInitiator.current == .user)  // outside any call

    _ = await fixture.call("list_open_tabs")
    // The policy looks the tab up (openTabs), then the tool finds and focuses it.
    #expect(!(await fixture.call("focus_tab", ["tab_id": "t_users"])).isError)
    // The policy reads the dashboards to check the call, then the tool opens or changes the one it checked.
    #expect(!(await fixture.call("open_dashboard", ["id": "ops"])).isError)
    let note: [String: JSONValue] = ["dashboard": "ops", "type": "text", "title": "Notes", "text": "Hi"]
    #expect(!(await fixture.call("save_dashboard_widget", note)).isError)
    // A filtered delete: the policy counts what it would delete first (a connect), then the tool deletes.
    let delete: [String: JSONValue] = [
        "connection": "c_rw", "database": "shop", "collection": "users", "filter": ["status": "inactive"],
    ]
    #expect(!(await fixture.call("delete_documents", delete)).isError)

    let app = fixture.app.initiators
    #expect(app["openTabs"] == [.agent, .agent, .agent])  // list_open_tabs, then focus_tab's policy and tool
    #expect(app["focusTab"] == [.agent])
    #expect(app["dashboards"] == [.agent, .agent])  // the policies of open_dashboard and save_dashboard_widget
    #expect(app["openDashboard"] == [.agent] && app["saveDashboardWidget"] == [.agent])
    #expect(fixture.directory.connectCalls == ["c_rw", "c_rw"])
    #expect(fixture.directory.connectInitiators == [.agent, .agent])  // the policy's count, then the tool's delete
}
