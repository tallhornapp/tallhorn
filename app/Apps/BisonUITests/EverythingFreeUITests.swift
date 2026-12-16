import BisonAXID
import XCTest

/// A fresh install has dashboards and AI agents, and nothing to buy (ADR 0020).
// spec: FREE-01
@MainActor
final class EverythingFreeUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = BisonAppDriver.launch()
        XCTAssertTrue(MainWindowPage(app: app).emptyState.waitForExistence(timeout: 10))
    }

    override func tearDown() {
        if let app { BisonAppDriver.quit(app) }
    }

    private func any(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id] }

    // spec: FREE-01, DSH-06
    func testNewDashboardOpensForEditing() {
        app.typeKey("n", modifierFlags: [.command, .option])

        XCTAssertTrue(any(AXID.Dashboard.view).waitForExistence(timeout: 10))
        let title = app.textFields[AXID.Dashboard.title]
        XCTAssertTrue(title.waitForExistence(timeout: 5), "the title is a field only while the dashboard is edited")
        XCTAssertEqual(title.value as? String, "New Dashboard")
        XCTAssertTrue(app.buttons[AXID.Dashboard.addWidget].firstMatch.isEnabled)
    }

    // spec: FREE-01, MCP-01
    func testAgentsSettingsOfferTheSwitchOff() {
        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(any(AXID.Settings.dataFontSize).waitForExistence(timeout: 5))
        // The main window's toolbar has an Agents button too, so look in the Settings window.
        app.windows.containing(.any, identifier: AXID.Settings.dataFontSize).firstMatch
            .toolbars.buttons["Agents"].click()

        let agentsSwitch = any(AXID.Agents.enable)
        XCTAssertTrue(agentsSwitch.waitForExistence(timeout: 5))
        XCTAssertTrue(agentsSwitch.isEnabled)
        XCTAssertEqual(agentsSwitch.value.map { "\($0)" }, "0")
        XCTAssertFalse(any(AXID.Agents.address).exists, "nothing listens until a person allows it")
    }

    // spec: FREE-01
    func testTheAppMenuSellsNothing() {
        let titles = app.menuBars.menuBarItems["Tallhorn"].menuItems.allElementsBoundByIndex.map(\.title)
        XCTAssertTrue(titles.contains { $0.hasPrefix("Settings") }, "the app menu was read: \(titles)")
        let forSale = titles.filter {
            $0.range(of: #"\b(Pro|Unlock|Purchases?|Trial)\b"#, options: .regularExpression) != nil
        }
        XCTAssertEqual(forSale, [])
    }
}
