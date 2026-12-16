import Foundation
import SuiteTestSupport
import Testing

@testable import BisonFeatures

private struct Item: Identifiable, Equatable {
    let id: String
    var size: Int?
}

/// Largest first, missing sizes last, then by name, as the overviews sort their number columns.
private func largestFirst(_ a: Item, _ b: Item) -> Bool {
    switch (a.size, b.size) {
    case (let x?, let y?) where x != y: x > y
    case (.some, nil): true
    case (nil, .some): false
    default: a.id < b.id
    }
}

@Test("statistics arriving one row at a time move only that row, without sorting every row again", .spec("UI-08"))
func overviewRowsUpdateIncrementally() {
    var comparisons = 0
    var rows = OverviewRows<Item> { a, b in
        comparisons += 1
        return largestFirst(a, b)
    }
    let count = 1_000
    rows.set((0..<count).map { Item(id: String(format: "c%04d", $0), size: nil) })
    #expect(rows.visible.map(\.id) == rows.all.map(\.id))

    comparisons = 0
    for index in stride(from: 0, to: count, by: 10) {
        rows.update(at: index) { $0.size = (index * 7_919) % 1_000 }
    }
    // Two binary searches per update; sorting 1,000 rows again would take thousands of comparisons each time.
    #expect(comparisons < 100 * 2 * 12)
    #expect(rows.visible == rows.all.sorted(by: largestFirst))
    #expect(rows.index(of: "c0010") == 10 && rows.index(of: "missing") == nil && rows[10].size == 190)
}

@Test("the filter and sort apply to updated rows; hidden rows change without showing")
func overviewRowsFilterAndSort() {
    var rows = OverviewRows<Item>(by: largestFirst)
    rows.set([Item(id: "orders", size: 5), Item(id: "users", size: 9), Item(id: "Order_log", size: 1)])
    rows.arrange(filter: "  ORD ", by: largestFirst)
    #expect(rows.visible.map(\.id) == ["orders", "Order_log"])
    rows.update(at: 2) { $0.size = 50 }
    rows.update(at: 1) { $0.size = 100 }  // filtered out: stays hidden
    #expect(rows.visible.map(\.id) == ["Order_log", "orders"])
    rows.arrange(filter: "", by: { $0.id.localizedStandardCompare($1.id) == .orderedAscending })
    #expect(rows.visible.map(\.id) == ["Order_log", "orders", "users"])
    rows.updateAll { $0.size = nil }
    #expect(rows.all.allSatisfy { $0.size == nil } && rows.visible.count == 3)
}

@Test("rows whose sort keys tie are still found and moved")
func overviewRowsTies() {
    // An order without a tiebreak: equal sizes compare as neither before nor after.
    var rows = OverviewRows<Item> { ($0.size ?? 0) > ($1.size ?? 0) }
    rows.set(["a", "b", "c", "d"].map { Item(id: $0, size: 1) })
    rows.update(at: 2) { $0.size = 5 }
    #expect(rows.visible.first?.id == "c" && rows.visible.count == 4)
    #expect(Set(rows.visible.map(\.id)) == ["a", "b", "c", "d"])
}
