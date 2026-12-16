import BSONCore
import BisonDomain
import BisonDriver
import Foundation
import MongoCore
import MongoTestSupport
import SuiteCore
import SuiteTestSupport
import Testing

@testable import BisonFeatures

/// Built widgets on a real server (DSH-08). The server reads a dotted `$project` key as a path (nesting the value),
/// and fails a whole pipeline on one value of the wrong type; the in-memory engine does neither, so only these tests
/// show it.
@Suite(.integrationOnly, .serialized)
struct DashboardChartsIntegrationTests {
    /// Runs `widgets` as a dashboard on a fresh database seeded with `documents` in `items`, and returns each widget's
    /// state.
    private func run(_ widgets: [DashboardWidget], on documents: [BSONDocument]) async throws -> [String: DashboardModel
        .WidgetState]
    {
        let cluster = try await TestCluster.shared()
        let profile = ConnectionProfile(name: "Test", uri: cluster.uri)
        let database = TestCluster.uniqueDatabaseName()
        let seed = try await LiveDatabaseConnector().connect(to: profile)
        _ = try await seed.insert(documents, into: MongoNamespace(database: database, collection: "items"))
        let workspace = WorkspaceModel(connections: [profile], connector: LiveDatabaseConnector())
        let placed = widgets.map { widget -> DashboardWidget in
            var widget = widget
            widget.source?.connection = "Test"
            widget.source?.database = database
            return widget
        }
        let model = DashboardModel(
            id: "d", dashboard: Dashboard(title: "D", widgets: placed), workspace: workspace,
            library: DashboardLibrary(store: InMemoryDashboards()), clock: TestClock())
        await model.runAndWait()
        let states = Dictionary(uniqueKeysWithValues: placed.map { ($0.id, model.state(of: $0)) })
        await workspace.disconnect(profile.id)
        let setup = try await MongoPool.open(uri: cluster.uri)
        _ = try await setup.command(["dropDatabase": 1], database: database)
        await setup.close()
        await seed.close()
        return states
    }

    private func widget(_ id: String, _ kind: DashboardWidget.Kind, _ chart: ChartQuery) -> DashboardWidget {
        DashboardWidget(
            id: id, title: id, kind: kind,
            source: DataSource(connection: "", database: "", collection: "items", query: "", chart: chart))
    }

    @Test(
        "charts on nested fields read the server's rows: the Other slice, several values, table columns",
        .spec("DSH-08"), .tags(.integration))
    func nestedFields() async throws {
        // Plans a…d with 4, 3, 2 and 1 users; ages 10, 20, 30… and a score per user.
        var documents: [BSONDocument] = []
        for (plan, count) in [("a", 4), ("b", 3), ("c", 2), ("d", 1)] {
            for _ in 0..<count {
                let n = documents.count + 1
                documents.append(
                    ["plan": .string(plan), "profile": ["age": .int32(Int32(n * 10)), "score": .int32(Int32(n))]])
            }
        }
        let age = ChartMeasure(field: "profile.age", aggregate: .sum)
        let plan = ChartDimension(field: "plan")
        let states = try await run(
            [
                widget(
                    "donut", .chart(ChartSpec(mark: .pie, x: "")),
                    ChartQuery(dimension: plan, measures: [age], sort: .valueDescending, limit: 2, showsOthers: true)),
                widget(
                    "bars", .chart(ChartSpec(mark: .bar, x: "")),
                    ChartQuery(
                        dimension: plan, measures: [age, ChartMeasure(field: "profile.score", aggregate: .max)],
                        sort: .categoryAscending)),
                widget(
                    "table", .table(TableSpec()),
                    ChartQuery(
                        dimension: plan,
                        measures: [age, ChartMeasure(field: "profile.score", aggregate: .mean, label: "Avg. score")],
                        sort: .categoryAscending)),
            ], on: documents)

        // Ages: a 10…40 (100), b 50…70 (180), c 80+90 (170), d 100. Top 2 by value: b, c; Other: a + d.
        guard case .loaded(.chart(let donut))? = states["donut"] else {
            Issue.record("donut: \(String(describing: states["donut"]))")
            return
        }
        #expect(donut.points.map(\.label) == ["b", "c", "Other"])
        #expect(donut.points.map(\.y) == [180, 170, 200])

        guard case .loaded(.chart(let bars))? = states["bars"] else {
            Issue.record("bars: \(String(describing: states["bars"]))")
            return
        }
        #expect(Set(bars.points.compactMap(\.series)) == ["sum(profile›age)", "max(profile›score)"])
        #expect(bars.points.count == 8 && bars.skipped == 0)

        guard case .loaded(.rows(let rows, _))? = states["table"] else {
            Issue.record("table: \(String(describing: states["table"]))")
            return
        }
        #expect(rows.first?.keys == ["plan", "sum(profile›age)", "Avg\u{2024} score"])
        #expect(rows.first?["sum(profile›age)"] == .int32(100) && rows.first?["Avg\u{2024} score"] == .double(2.5))
    }

    @Test(
        "one value of another type doesn't fail a binned or measured category on the server", .spec("DSH-08"),
        .tags(.integration))
    func mixedTypes() async throws {
        let documents: [BSONDocument] = [
            ["n": 12, "t": .date(1_767_225_600_000), "a": .array(BSONDocument(array: [1, 2]))],
            ["n": "twelve", "t": "yesterday", "a": "not an array"],
            ["n": 17.5, "t": .date(1_767_312_000_000), "a": .array(BSONDocument(array: [3]))],
        ]
        let table = DashboardWidget.Kind.table(TableSpec())
        let states = try await run(
            [
                widget("bins", table, ChartQuery(dimension: ChartDimension(field: "n", binning: .number(10)))),
                widget("days", table, ChartQuery(dimension: ChartDimension(field: "t", binning: .period(.day)))),
                widget("hours", table, ChartQuery(dimension: ChartDimension(field: "t", binning: .cyclic(.hourOfDay)))),
                widget("lengths", table, ChartQuery(dimension: ChartDimension(field: "a", array: .length))),
                widget("first", table, ChartQuery(dimension: ChartDimension(field: "a", array: .element(0)))),
            ], on: documents)
        for (id, state) in states {
            guard case .loaded(.rows(let rows, _)) = state else {
                Issue.record("\(id): \(state)")
                continue
            }
            #expect(rows.count == 3 || rows.count == 2, "\(id): \(rows)")
        }
        guard case .loaded(.rows(let bins, _))? = states["bins"] else { return }
        let counts = Dictionary(uniqueKeysWithValues: bins.map { ($0["n (bins of 10)"] ?? .null, $0["count"]) })
        #expect(counts == [.null: .int32(1), .double(10): .int32(2)])
    }
}
