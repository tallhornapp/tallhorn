import BSONCore
import Foundation

/// Chart points from query rows (DSH-03). Values become `Double` for plotting only; nothing here is written back or
/// exported, and the metric and table paths keep the exact values.
public struct ChartData: Hashable, Sendable {
    /// What the x values are. Every point uses the same kind, because a chart axis is one type.
    public enum XKind: Hashable, Sendable {
        case text, number, date
    }

    public struct Point: Hashable, Sendable {
        /// Display label, always set (the text axis and tooltips use it).
        public var label: String
        public var number: Double?
        public var date: Date?
        public var y: Double
        public var series: String?

        public init(label: String, number: Double? = nil, date: Date? = nil, y: Double, series: String? = nil) {
            self.label = label
            self.number = number
            self.date = date
            self.y = y
            self.series = series
        }
    }

    public static let maxPoints = 1_000

    public var kind: XKind
    public var points: [Point]
    /// Rows left out because `x` was missing or `y` wasn't a number.
    public var skipped: Int
    /// Whether more points were available than `maxPoints`.
    public var truncated: Bool
    /// For x values that are number bins: each point's x is a bin's lower bound and the bin spans this much (QA
    /// F-M12-5: a bin drawn as a bare number read "0 to 1" whatever its size).
    public var binSize: Double?

    public var hasSeries: Bool { points.contains { $0.series != nil } }

    public init(kind: XKind, points: [Point], skipped: Int = 0, truncated: Bool = false, binSize: Double? = nil) {
        self.kind = kind
        self.points = points
        self.skipped = skipped
        self.truncated = truncated
        self.binSize = binSize
    }

    /// Number-binned points labelled with their bins: "0 – 1,000,000,000,000,000".
    public func binned(by size: Double, locale: Locale = .current) -> ChartData {
        guard kind == .number, size > 0, size.isFinite else { return self }
        var data = self
        data.binSize = size
        data.points = points.map { point in
            guard let lower = point.number else { return point }
            var labelled = point
            let from = lower.formatted(.number.locale(locale))
            let to = (lower + size).formatted(.number.locale(locale))
            labelled.label = String(localized: "chartData.binRange", defaultValue: "\(from) – \(to)")
            return labelled
        }
        return data
    }
}

/// A single value for a metric widget, formatted exactly (Int64 and Decimal128 aren't rounded).
public struct MetricValue: Hashable, Sendable {
    public var text: String
    public var unit: String?

    public init(text: String, unit: String?) {
        self.text = text
        self.unit = unit
    }
}

public enum DashboardData {
    /// Chart points for `documents`. Without `spec.y`, rows are counted per x (and series), in first-seen order.
    public static func chart(_ documents: [BSONDocument], spec: ChartSpec) -> ChartData {
        struct Row {
            var x: BSONValue
            var y: Double
            var series: String?
        }
        var rows: [Row] = []
        var skipped = 0
        for document in documents {
            guard let x = document[path: spec.x], x != .null, x != .undefined else {
                skipped += 1
                continue
            }
            let series = spec.mark == .pie ? nil : spec.series.flatMap { document[path: $0] }.map(label)
            if let yPath = spec.y {
                guard let y = document[path: yPath].flatMap(number) else {
                    skipped += 1
                    continue
                }
                rows.append(Row(x: x, y: y, series: series))
            } else {
                rows.append(Row(x: x, y: 1, series: series))
            }
        }
        if spec.y == nil { rows = counted(rows) }

        let kind: ChartData.XKind =
            rows.allSatisfy({ date($0.x) != nil }) && !rows.isEmpty
            ? .date : rows.allSatisfy({ number($0.x) != nil }) && !rows.isEmpty && spec.mark != .pie ? .number : .text
        let truncated = rows.count > ChartData.maxPoints
        let points = rows.prefix(ChartData.maxPoints).map { row in
            ChartData.Point(
                label: label(row.x), number: kind == .number ? number(row.x) : nil,
                date: kind == .date ? date(row.x) : nil, y: row.y, series: row.series)
        }
        return ChartData(kind: kind, points: Array(points), skipped: skipped, truncated: truncated)

        func counted(_ rows: [Row]) -> [Row] {
            struct Key: Hashable {
                var x: BSONValue
                var series: String?
            }
            var order: [Key] = []
            var counts: [Key: Double] = [:]
            for row in rows {
                let key = Key(x: row.x, series: row.series)
                if counts[key] == nil { order.append(key) }
                counts[key, default: 0] += 1
            }
            return order.map { Row(x: $0.x, y: counts[$0] ?? 0, series: $0.series) }
        }
    }

    /// The metric for a query result: the count itself, `spec.field` of the first row, or the first row's first
    /// number. Nil when there's nothing to show.
    public static func metric(_ result: QueryResult, spec: MetricSpec, locale: Locale = .current) -> MetricValue? {
        let value: BSONValue?
        switch result {
        case .count(let count):
            value = .int64(count)
        case .documents(let documents, _):
            guard let first = documents.first else { return nil }
            if let field = spec.field {
                value = first[path: field]
            } else {
                value = first.first { number($0.value) != nil }?.value
            }
        case .values(let values, _):
            value = values.first
        }
        guard let value else { return nil }
        return MetricValue(text: metricText(value, locale: locale), unit: spec.unit)
    }

    /// Rows reduced to `columns` (dotted paths become top-level keys, in order). Values are copied exactly;
    /// a missing field is left out of that row. Empty `columns` keeps rows as they are.
    public static func table(_ documents: [BSONDocument], columns: [String]) -> [BSONDocument] {
        guard !columns.isEmpty else { return documents }
        return documents.map { document in
            let pairs = columns.compactMap { path in document[path: path].map { (path, $0) } }
            return (try? BSONDocument(pairs)) ?? BSONDocument()
        }
    }

    /// Rows for a result: documents as they are, and distinct values as `{ value: … }`.
    public static func rows(_ result: QueryResult) -> [BSONDocument] {
        switch result {
        case .documents(let documents, _): documents
        case .values(let values, _): values.map { ["value": $0] }
        case .count(let count): [["count": .int64(count)]]
        }
    }

    // MARK: Values

    /// Plotting only: an approximation is fine here, and only here.
    static func number(_ value: BSONValue) -> Double? {
        switch value {
        case .int32(let v): Double(v)
        case .int64(let v): Double(v)
        case .double(let v): v.isFinite ? v : nil
        case .decimal128(let v): Double(v.description).flatMap { $0.isFinite ? $0 : nil }
        default: nil
        }
    }

    static func date(_ value: BSONValue) -> Date? {
        if case .date(let milliseconds) = value { return Date(timeIntervalSince1970: Double(milliseconds) / 1_000) }
        return nil
    }

    /// Sanitized and capped, like grid cells: values come from documents, which are untrusted.
    static func label(_ value: BSONValue) -> String {
        DisplayFormatter.preview(value, maxLength: 80)
    }

    private static func metricText(_ value: BSONValue, locale: Locale) -> String {
        switch value {
        case .int32(let v): v.formatted(.number.locale(locale))
        case .int64(let v): v.formatted(.number.locale(locale))
        // Doubles and decimals keep their digits; grouping would imply a precision the value may not have.
        default: DisplayFormatter.preview(value, maxLength: 40)
        }
    }
}
