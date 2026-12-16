import BSONCore
import BisonDomain
import BisonTestSupport
import Foundation
import MCPCore
import MCPWire
import SuiteTestSupport
import Testing

@testable import BisonMCP

/// `save_dashboard_widget` builds the widget's pipeline while deciding whether to allow the call (before any approval,
/// on any visible connection), and again to check it: out-of-range values are held in range there and a NUL in a
/// field name is refused, so no agent can crash Bison with a `build` (DSH-05, DSH-08).
private let base: [String: JSONValue] = [
    "new_dashboard": "New", "connection": "c_show", "database": "shop", "collection": "users", "type": "chart",
    "title": "Built",
]

@Test(
    "an agent's build with out-of-range values is held in range, not a crash", .spec("DSH-08", "DSH-05"),
    arguments: [
        (
            ["dimension": ["field": "tags", "array": "element", "index": 3_000_000_000]] as JSONValue,
            ChartDimension(field: "tags", array: .element(Int(Int32.max))), nil as ChartFilter.Condition?
        ),
        (
            ["dimension": ["field": "n", "binning": "number", "size": 1e19]],
            ChartDimension(field: "n", binning: .number(ChartBinning.maxBinSize)), nil
        ),
        (
            [
                "dimension": ["field": "plan"],
                "filters": [["field": "t", "type": "last", "amount": 1_000_000_000_000_000, "unit": "day"]],
            ],
            ChartDimension(field: "plan"), .last(ChartFilter.maxAmount, .day)
        ),
        (
            [
                "dimension": ["field": "plan"],
                "filters": [["field": "t", "type": "last", "amount": 1_000_000_000, "unit": "year"]],
            ],
            ChartDimension(field: "plan"), .last(ChartFilter.maxAmount, .year)
        ),
    ] as [(JSONValue, ChartDimension, ChartFilter.Condition?)])
func saveWidgetHoldsBuildsInRange(build: JSONValue, dimension: ChartDimension, filter: ChartFilter.Condition?)
    async throws
{
    let fixture = try Fixture()
    var arguments = base
    arguments["build"] = build
    let result = await fixture.call("save_dashboard_widget", arguments)
    #expect(!result.isError, "\(result.text)")
    let chart = try #require(fixture.app.addedWidgets.last?.source?.chart)
    #expect(chart.dimension == dimension)
    #expect(chart.filters.first?.condition == filter)
}

@Test(
    "an agent's build with a NUL in a field name or label is refused with a message", .spec("DSH-08", "DSH-05"),
    arguments: [
        ["fields": ["a\u{0}"]] as JSONValue,
        ["dimension": ["field": "a\u{0}"]],
        ["dimension": ["field": "plan"], "measures": [["aggregate": "count", "label": "a\u{0}"]]],
        ["dimension": ["field": "plan"], "filters": [["field": "a\u{0}", "type": "exists"]]],
    ])
func saveWidgetRefusesNULNames(build: JSONValue) async throws {
    let fixture = try Fixture()
    var arguments = base
    arguments["build"] = build
    arguments["type"] = "table"
    let result = await fixture.call("save_dashboard_widget", arguments)
    #expect(result.code == "invalid_argument", "\(result.text)")
    #expect(result.text.contains("field name that isn't valid"))
    #expect(fixture.app.addedWidgets.isEmpty)
}

// QA F-M13-6: Bison calls a metric a Number widget; an agent asked for one used "number" and was refused.
@Test("“number” makes a metric widget, as Tallhorn's Number widget is called", .spec("DSH-03", "DSH-07"))
func numberIsAMetric() async throws {
    let fixture = try Fixture()
    var arguments = base
    arguments["type"] = "number"
    arguments["query"] = "db.users.countDocuments({})"
    let result = await fixture.call("save_dashboard_widget", arguments)
    #expect(!result.isError, "\(result.text)")
    guard case .metric? = fixture.app.addedWidgets.last?.kind else {
        Issue.record("expected a metric: \(String(describing: fixture.app.addedWidgets.last?.kind))")
        return
    }
    arguments["type"] = "gauge"
    let refused = await fixture.call("save_dashboard_widget", arguments)
    #expect(refused.isError && refused.text.contains("number"), "\(refused.text)")
}
