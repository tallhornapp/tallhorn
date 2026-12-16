import Foundation

/// An overview table's rows: in list order, and filtered by name and sorted for display.
///
/// Statistics arrive one row at a time (four requests at a time, for thousands of collections), so a changed row
/// moves to its new place with a binary search instead of every row being filtered and sorted again on each update.
struct OverviewRows<Row: Identifiable> where Row.ID == String {
    /// Every row, in list order.
    private(set) var all: [Row] = []
    /// The rows whose id (their name) contains the filter, in sort order.
    private(set) var visible: [Row] = []
    private var positions: [String: Int] = [:]
    private var filter = ""
    private var precedes: (Row, Row) -> Bool

    /// - Parameter precedes: the sort order; a strict total order (ties broken by name).
    init(by precedes: @escaping (Row, Row) -> Bool) {
        self.precedes = precedes
    }

    subscript(index: Int) -> Row { all[index] }

    func index(of id: String) -> Int? { positions[id] }

    /// Replaces every row.
    mutating func set(_ rows: [Row]) {
        all = rows
        positions = Dictionary(rows.enumerated().map { ($1.id, $0) }) { first, _ in first }
        rebuild()
    }

    /// Filters by name (case-insensitively, ignoring surrounding spaces) and sorts by `precedes`.
    mutating func arrange(filter: String, by precedes: @escaping (Row, Row) -> Bool) {
        self.filter = filter.trimmingCharacters(in: .whitespaces)
        self.precedes = precedes
        rebuild()
    }

    /// Changes one row and moves it to its place among the visible rows.
    mutating func update(at index: Int, _ change: (inout Row) -> Void) {
        let old = all[index]
        change(&all[index])
        guard matches(old) else { return }
        if let shown = position(of: old) { visible.remove(at: shown) }
        visible.insert(all[index], at: insertionIndex(of: all[index]))
    }

    /// Changes any number of rows, then filters and sorts them all again (for rare, wholesale changes).
    mutating func updateAll(_ change: (inout Row) -> Void) {
        for index in all.indices { change(&all[index]) }
        rebuild()
    }

    private func matches(_ row: Row) -> Bool {
        filter.isEmpty || row.id.localizedCaseInsensitiveContains(filter)
    }

    private mutating func rebuild() {
        visible = all.filter(matches).sorted(by: precedes)
    }

    /// Where `row` goes among the visible rows: after every row that precedes it.
    private func insertionIndex(of row: Row) -> Int {
        var low = 0
        var high = visible.count
        while low < high {
            let middle = (low + high) / 2
            if precedes(visible[middle], row) { low = middle + 1 } else { high = middle }
        }
        return low
    }

    /// The visible position of `row` as it was before a change; found by its sort keys, by its id as a fallback.
    private func position(of row: Row) -> Int? {
        let index = insertionIndex(of: row)
        if index < visible.count, visible[index].id == row.id { return index }
        return visible.firstIndex { $0.id == row.id }
    }
}
