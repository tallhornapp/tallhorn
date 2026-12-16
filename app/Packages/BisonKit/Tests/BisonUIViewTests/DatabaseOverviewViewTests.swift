import AppKit
import BSONCore
import BisonDomain
import BisonFeatures
import BisonTestSupport
import Foundation
import SnapshotTesting
import SuiteCore
import SuiteTestSupport
import SwiftUI
import Testing

@testable import BisonUI

@MainActor
private func snapshot(
    _ view: some View, _ name: String, _ appearance: SnapshotAppearance = .light,
    size: CGSize = CGSize(width: 1000, height: 420), testName: String = #function
) {
    assertHostedSnapshot(
        of: view, size: size, appearance: appearance, as: .image(precision: 0.995, perceptualPrecision: 0.98),
        named: "\(name)-\(appearance.rawValue)", testName: testName)
}

nonisolated private let refused = Problem(title: "Not allowed", message: "no", details: "not authorized (code 13)")

/// The sample catalog's qa_shop, with properties on a few collections so the badges show.
@MainActor
private func shopOverview(
    totals: DatabaseStats = DatabaseStats(), stats script: @escaping @Sendable (String) async throws -> CollectionStats
) async throws -> DatabaseOverviewModel {
    var capped = CollectionProperties()
    capped.isCapped = true
    capped.cappedSize = 1_048_576
    var validated = CollectionProperties()
    validated.hasValidator = true
    validated.collationLocale = "fr"
    var view = CollectionProperties()
    view.viewOn = "orders"
    var series = CollectionProperties()
    series.timeField = "ts"
    let client = try await ScriptedStatsClient(
        collections: .success([
            CollectionInfo(name: "audit_log", properties: capped),
            CollectionInfo(name: "metrics", kind: .timeseries, properties: series),
            CollectionInfo(name: "orders"),
            CollectionInfo(name: "paid_orders", kind: .view, properties: view),
            CollectionInfo(name: "users", properties: validated),
        ]),
        totals: { _ in totals }, script: script)
    return DatabaseOverviewModel(database: "qa_shop", client: client)
}

nonisolated private let sizes: [String: CollectionStats] = [
    "audit_log": CollectionStats(
        count: 12_400, dataSize: 1_040_000, storageSize: 1_048_576, freeStorageSize: 0, indexCount: 1,
        indexSize: 139_264),
    "metrics": CollectionStats(
        count: 310, dataSize: 2_900_000, storageSize: 610_304, indexCount: 1, indexSize: 45_056),
    "orders": CollectionStats(
        count: 1_204_332, dataSize: 612_000_000, storageSize: 188_000_000, freeStorageSize: 12_000_000, indexCount: 4,
        indexSize: 96_000_000, shards: 2),
    "users": CollectionStats(
        count: 48_120, dataSize: 21_300_000, storageSize: 7_700_000, indexCount: 3, indexSize: 3_100_000),
]

@MainActor
@Test(
    "the overview lists collections with sizes, counts and properties", .tags(.snapshot), .spec("UI-08"),
    arguments: SnapshotAppearance.allCases)
func overviewLoaded(appearance: SnapshotAppearance) async throws {
    let model = try await shopOverview(
        totals: DatabaseStats(
            collections: 4, views: 1, objects: 1_265_162, dataSize: 637_240_000, storageSize: 197_358_880,
            indexes: 9, indexSize: 99_284_320)
    ) { sizes[$0]! }
    await model.load()
    #expect(model.pendingCount == 0)
    snapshot(DatabaseOverviewView(model: model), "loaded", appearance)
}

@MainActor
@Test("while statistics load, numbers show placeholders", .tags(.snapshot), .spec("UI-08"))
func overviewPending() async throws {
    let model = try await shopOverview { name in
        if name == "orders" { return sizes[name]! }
        try await Task.sleep(for: .seconds(60))
        return sizes[name]!
    }
    let task = Task { await model.load() }
    try await waitWhile { model.collections.value?.first(where: { $0.id == "orders" })?.loaded == nil }
    snapshot(DatabaseOverviewView(model: model), "pending")
    task.cancel()
    await task.value
}

@MainActor
@Test("a user without statistics privileges sees the list and why sizes are missing", .tags(.snapshot), .spec("UI-08"))
func overviewNotAllowed() async throws {
    let model = try await shopOverview { _ in throw StatsNotAllowed(refused) }
    await model.load()
    #expect(model.statsProblem == refused)
    snapshot(DatabaseOverviewView(model: model), "notAllowed")
}

@MainActor
@Test("a failed row shows a dash; empty, failed and filtered-out states explain themselves", .tags(.snapshot))
func overviewStates() async throws {
    let failing = try await shopOverview { name in
        if name == "users" { throw Problem(title: "The query took too long", message: "stopped") }
        return sizes[name]!
    }
    await failing.load()
    snapshot(DatabaseOverviewView(model: failing), "rowFailed")

    let empty = DatabaseOverviewModel(
        database: "qa_empty",
        client: try await ScriptedStatsClient(collections: .success([])) { _ in CollectionStats() })
    await empty.load()
    snapshot(DatabaseOverviewView(model: empty), "empty", size: CGSize(width: 700, height: 360))

    let broken = DatabaseOverviewModel(
        database: "qa_shop",
        client: try await ScriptedStatsClient(
            collections: .failure(
                Problem(
                    title: "Can't reach sample.local", message: "No server responded in time.",
                    recoverySuggestion: "Check that the server is running."))
        ) { _ in CollectionStats() })
    await broken.load()
    snapshot(DatabaseOverviewView(model: broken), "failed", size: CGSize(width: 700, height: 360))

    let filtered = try await shopOverview { sizes[$0]! }
    await filtered.load()
    filtered.filterText = "zzz"
    snapshot(DatabaseOverviewView(model: filtered), "noMatch", size: CGSize(width: 700, height: 360))

    let idle = try await shopOverview { sizes[$0]! }
    snapshot(DatabaseOverviewView(model: idle).task {}, "loading", size: CGSize(width: 700, height: 360))
}

@MainActor
@Test("clicking a column header sorts the model; numbers start largest first", .spec("UI-08"))
func headerSorting() async throws {
    let model = try await shopOverview { sizes[$0]! }
    await model.load()
    let view = DatabaseOverviewView(model: model)
    #expect(view.sortOrder.wrappedValue == [DatabaseOverviewView.comparator(.name, ascending: true)])
    view.sortOrder.wrappedValue = [DatabaseOverviewView.comparator(.dataSize)]
    #expect(model.sort == DatabaseOverviewModel.Sort(.dataSize, ascending: false))
    #expect(model.visibleRows.first?.id == "orders")
    view.sortOrder.wrappedValue = [DatabaseOverviewView.comparator(.properties)]
    #expect(model.sort == DatabaseOverviewModel.Sort(.properties, ascending: true))
    for column in DatabaseOverviewModel.Column.allCases {
        view.sortOrder.wrappedValue = [DatabaseOverviewView.comparator(column, ascending: true)]
        #expect(model.sort == DatabaseOverviewModel.Sort(column, ascending: true))
    }
    view.sortOrder.wrappedValue = []
    #expect(model.sort.column == .properties)
    // Each column has its own key path, so a header click maps back to exactly one column.
    let row = try #require(model.visibleRows.first)
    let keys = DatabaseOverviewModel.Column.allCases.map { row[keyPath: DatabaseOverviewView.keyPath(for: $0)] }
    #expect(Set(keys).count == DatabaseOverviewModel.Column.allCases.count)
}

@MainActor
@Test("the row menu copies names and refreshes statistics", .spec("UI-08"))
func rowMenu() async throws {
    let model = try await shopOverview { sizes[$0]! }
    await model.load()
    let pasteboard = NSPasteboard(name: NSPasteboard.Name("bison.test.\(UUID().uuidString)"))
    var opened: [String] = []
    let menu = OverviewMenu(
        model: model, names: ["users", "orders"], open: { name, _ in opened.append(name) }, pasteboard: pasteboard)
    menu.copyNames()
    #expect(pasteboard.string(forType: .string) == "orders\nusers")
    // The overview's own task re-reads them (bumping the generation restarts it); here the test runs the load.
    menu.refreshStats()
    #expect(model.pendingCount == 2 && model.loadGeneration == 1)
    await model.load()
    #expect(model.pendingCount == 0)
    // The items for one row and for several, laid out as buttons (a real menu needs a click to open).
    snapshot(
        HStack(alignment: .top) {
            VStack(alignment: .leading) { OverviewMenu(model: model, names: ["users"], open: { _, _ in }) }
            VStack(alignment: .leading) { menu }
        }, "menu", size: CGSize(width: 420, height: 240))
    #expect(opened.isEmpty)
}

// MARK: Connection overview (UI-09)

nonisolated private let databaseTotals: [String: DatabaseStats] = [
    "admin": DatabaseStats(
        collections: 1, objects: 3, dataSize: 1_200, storageSize: 36_864, indexes: 2, indexSize: 36_864),
    "blog": DatabaseStats(
        collections: 6, objects: 84_200, dataSize: 96_000_000, storageSize: 31_000_000, indexes: 11,
        indexSize: 4_300_000),
    "shop": DatabaseStats(
        collections: 12, objects: 1_265_162, dataSize: 637_240_000, storageSize: 197_358_880, indexes: 28,
        indexSize: 99_284_320),
]

@MainActor
private func connectionOverview(
    stats: @escaping @Sendable (String) async throws -> DatabaseStats = { databaseTotals[$0]! }
) async throws -> ConnectionOverviewModel {
    let client = try await ScriptedStatsClient(
        collections: .success([]),
        databases: [
            DatabaseInfo(name: "admin", sizeOnDisk: 73_728), DatabaseInfo(name: "blog", sizeOnDisk: 35_300_000),
            DatabaseInfo(name: "shop", sizeOnDisk: 296_643_200),
        ],
        totals: stats
    ) { _ in CollectionStats() }
    return ConnectionOverviewModel(client: client)
}

@MainActor
@Test(
    "a connection lists its databases with sizes and totals", .tags(.snapshot), .spec("UI-09"),
    arguments: SnapshotAppearance.allCases)
func connectionOverviewLoaded(appearance: SnapshotAppearance) async throws {
    let model = try await connectionOverview()
    await model.load()
    snapshot(ConnectionOverviewView(model: model, host: "localhost:27017"), "loaded", appearance)
}

@MainActor
@Test("connection overview states: refused, failed row, empty, failed list, no match", .tags(.snapshot), .spec("UI-09"))
func connectionOverviewStates() async throws {
    let refusing = try await connectionOverview { _ in throw StatsNotAllowed(refused) }
    await refusing.load()
    snapshot(ConnectionOverviewView(model: refusing, host: "localhost:27017"), "notAllowed")

    let partial = try await connectionOverview { name in
        if name == "blog" { throw Problem(title: "The query took too long", message: "stopped") }
        if name == "admin" { try await Task.sleep(for: .seconds(60)) }
        return databaseTotals[name]!
    }
    let task = Task { await partial.load() }
    while partial.databases.value?.first(where: { $0.id == "blog" })?.stats == .pending
        || partial.databases.value?.first(where: { $0.id == "shop" })?.loaded == nil
    {
        await Task.yield()
    }
    snapshot(ConnectionOverviewView(model: partial, host: "localhost:27017"), "partial")
    task.cancel()
    await task.value

    let empty = ConnectionOverviewModel(
        client: try await ScriptedStatsClient(collections: .success([]), databases: []) { _ in CollectionStats() })
    await empty.load()
    snapshot(ConnectionOverviewView(model: empty, host: "h"), "empty", size: CGSize(width: 700, height: 360))

    let broken = ConnectionOverviewModel(
        client: try await ScriptedStatsClient(collections: .failure(Problem(title: "Can't reach h", message: "down"))) {
            _ in CollectionStats()
        })
    await broken.load()
    snapshot(ConnectionOverviewView(model: broken, host: "h"), "failed", size: CGSize(width: 700, height: 360))

    let filtered = try await connectionOverview()
    await filtered.load()
    filtered.filterText = "zzz"
    snapshot(ConnectionOverviewView(model: filtered, host: "h"), "noMatch", size: CGSize(width: 700, height: 360))
}

@MainActor
@Test("connection overview: header clicks sort; the menu copies names", .spec("UI-09"))
func connectionOverviewInteractions() async throws {
    let model = try await connectionOverview()
    await model.load()
    let view = ConnectionOverviewView(model: model, host: "h")
    #expect(view.sortOrder.wrappedValue == [ConnectionOverviewView.comparator(.name, ascending: true)])
    view.sortOrder.wrappedValue = [ConnectionOverviewView.comparator(.sizeOnDisk)]
    #expect(model.sort == ConnectionOverviewModel.Sort(.sizeOnDisk, ascending: false))
    #expect(model.visibleRows.first?.id == "shop")
    for column in ConnectionOverviewModel.Column.allCases {
        view.sortOrder.wrappedValue = [ConnectionOverviewView.comparator(column, ascending: true)]
        #expect(model.sort == ConnectionOverviewModel.Sort(column, ascending: true))
    }
    view.sortOrder.wrappedValue = []
    #expect(model.sort.column == .indexSize)
    let row = try #require(model.visibleRows.first)
    let keys = ConnectionOverviewModel.Column.allCases.map { row[keyPath: ConnectionOverviewView.keyPath(for: $0)] }
    #expect(Set(keys).count == ConnectionOverviewModel.Column.allCases.count)

    let pasteboard = NSPasteboard(name: NSPasteboard.Name("bison.test.\(UUID().uuidString)"))
    let menu = DatabaseMenu(names: ["shop", "blog"], open: { _ in }, pasteboard: pasteboard)
    menu.copyNames()
    #expect(pasteboard.string(forType: .string) == "blog\nshop")
    snapshot(
        HStack(alignment: .top) {
            VStack(alignment: .leading) { DatabaseMenu(names: ["shop"], open: { _ in }) }
            VStack(alignment: .leading) { menu }
        }, "menu", size: CGSize(width: 300, height: 120))
}

// QA F-M4-8: dashes read "–" in one table and "Not available" in the other, and refused statistics said nothing.
@MainActor
@Test("every dash reads “Not available”, with why as its tooltip", .spec("UI-08", "UI-09"), .timeLimit(.minutes(3)))
func overviewDashes() async {
    let view = await hostView(
        VStack {
            OverviewNumber(state: .loaded(DatabaseOverviewModel.unknown), reason: "Buckets")
            OverviewNumber(state: .notApplicable, reason: "Refused")
            OverviewNumber(state: .loaded("12"))
        }, size: CGSize(width: 120, height: 90))
    let elements = hostedElements(in: view)
    #expect(elements.filter { $0.text == "Not available" }.map(\.help) == ["Buckets", "Refused"])
    #expect(elements.contains { $0.text == "12" })
    let row = ConnectionOverviewModel.Row(
        info: DatabaseInfo(name: "qa_shop"), stats: .pending, listedCollections: 3, listedViews: 1)
    #expect(ConnectionOverviewView.collectionsHelp(row) == "3 collections and 1 view")
    #expect(
        ConnectionOverviewView.collectionsHelp(
            ConnectionOverviewModel.Row(info: DatabaseInfo(name: "a"), stats: .pending)
        ).isEmpty)
}

/// Every view under `view`, depth first.
@MainActor
private func descendants(of view: NSView) -> [NSView] {
    view.subviews.flatMap { [$0] + descendants(of: $0) }
}

@MainActor
@Test(
    "at the default window size the overviews' columns fit the pane, each header whole", .spec("UI-08", "UI-09"),
    .timeLimit(.minutes(3)))
func overviewColumnsFit() async throws {
    let database = try await shopOverview { sizes[$0]! }
    await database.load()
    try await expectColumnsFit(DatabaseOverviewView(model: database))
    let connection = try await connectionOverview()
    await connection.load()
    try await expectColumnsFit(ConnectionOverviewView(model: connection, host: "localhost:27017"))
}

/// Hosted in the default window's detail column, `view`'s table needs no sideways scrolling and no header is cut off.
@MainActor
private func expectColumnsFit(_ view: some View) async throws {
    let host = await hostView(view, size: CGSize(width: MainWindowLayout.detailIdealWidth, height: 420))
    let table = try #require(descendants(of: host).compactMap { $0 as? NSTableView }.first)
    let clip = try #require(table.enclosingScrollView?.contentView)
    #expect(table.frame.width <= clip.bounds.width + 0.5, "the table scrolls sideways: \(table.frame.width)")
    for column in table.tableColumns {
        #expect(column.headerCell.cellSize.width <= column.width + 0.5, "\(column.title) is cut off")
    }
}
