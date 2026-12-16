import BSONCore
import BisonDomain
import Foundation
import SuiteCore

/// The file format of an export (IO-01).
nonisolated public enum ExportFormat: String, CaseIterable, Sendable, Hashable {
    /// `[\n` + documents joined by `,\n` + `\n]`.
    case jsonArray
    /// Newline-delimited JSON: one document per line.
    case ndjson
    /// RFC 4180 CSV with dotted-path columns.
    case csv

    public var title: String {
        switch self {
        case .jsonArray: String(localized: "exportOptions.jsonArray", defaultValue: "JSON Array")
        case .ndjson:
            String(localized: "exportOptions.ndjsonOneDocumentPer", defaultValue: "NDJSON (One Document per Line)")
        case .csv: String(localized: "exportOptions.csv", defaultValue: "CSV")
        }
    }

    public var fileExtension: String {
        switch self {
        case .jsonArray: "json"
        case .ndjson: "ndjson"
        case .csv: "csv"
        }
    }
}

/// Extended JSON flavour for the JSON formats.
nonisolated public enum ExportEJSONMode: String, CaseIterable, Sendable, Hashable {
    /// Readable; numbers that fit JSON stay plain, other types keep `$`-wrappers.
    case relaxed
    /// Every type explicit (`{"$numberInt": "1"}`): the safest for machine round-trips.
    case canonical

    public var title: String {
        switch self {
        case .relaxed: String(localized: "exportOptions.relaxedExtendedJson", defaultValue: "Relaxed Extended JSON")
        case .canonical:
            String(localized: "exportOptions.canonicalExtendedJson", defaultValue: "Canonical Extended JSON")
        }
    }
}

/// What gets exported.
nonisolated public enum ExportSource: Hashable, Sendable {
    /// The current query as run in the Documents tab: filter, sort, projection, collation, skip and limit
    /// (`limit` 0 means no limit).
    case query(FindQuery)
    /// Every document of the collection, in natural order.
    case collection
    /// The results of an aggregation pipeline. Pipelines with `$out`/`$merge` are refused.
    case pipeline([BSONDocument], allowDiskUse: Bool = false)

    var target: ExplainTarget {
        switch self {
        case .query(let query): .find(query)
        case .collection: .find(FindQuery(limit: 0))
        case .pipeline(let pipeline, let allowDiskUse): .aggregate(pipeline, allowDiskUse: allowDiskUse)
        }
    }
}

/// Everything the export sheet lets the person choose.
nonisolated public struct ExportOptions: Hashable, Sendable {
    public var source: ExportSource
    public var format: ExportFormat
    public var ejsonMode: ExportEJSONMode
    /// CSV only: dotted paths, in file order.
    public var csvColumns: [String]
    /// CSV only.
    public var csvIncludesHeader: Bool
    /// CSV only: prefix cells a spreadsheet would run as formulas with `'` (on by default; see `CSVFlattener`).
    public var csvDefusesFormulas: Bool

    public init(
        source: ExportSource = .collection, format: ExportFormat = .jsonArray, ejsonMode: ExportEJSONMode = .canonical,
        csvColumns: [String] = [], csvIncludesHeader: Bool = true, csvDefusesFormulas: Bool = true
    ) {
        self.csvDefusesFormulas = csvDefusesFormulas
        self.source = source
        self.format = format
        self.ejsonMode = ejsonMode
        self.csvColumns = csvColumns
        self.csvIncludesHeader = csvIncludesHeader
    }
}

/// How far an export has got.
nonisolated public struct ExportProgress: Hashable, Sendable {
    public var documentsWritten: Int
    /// Known when it was cheap to find out (estimated count, or a quick exact count); nil for pipelines.
    public var totalDocuments: Int64?
    public var bytesWritten: Int64
    public var elapsed: Duration

    public init(
        documentsWritten: Int = 0, totalDocuments: Int64? = nil, bytesWritten: Int64 = 0, elapsed: Duration = .zero
    ) {
        self.documentsWritten = documentsWritten
        self.totalDocuments = totalDocuments
        self.bytesWritten = bytesWritten
        self.elapsed = elapsed
    }

    /// `0...1` when the total is known.
    public var fractionCompleted: Double? {
        guard let totalDocuments, totalDocuments > 0 else { return nil }
        return min(1, Double(documentsWritten) / Double(totalDocuments))
    }

    /// Average documents per second so far; nil before any time has passed.
    public var documentsPerSecond: Double? {
        let seconds = elapsed.seconds
        return seconds > 0 ? Double(documentsWritten) / seconds : nil
    }
}

/// The result of a finished export.
nonisolated public struct ExportSummary: Hashable, Sendable {
    public var destination: URL
    public var format: ExportFormat
    public var documents: Int
    public var bytes: Int64
    public var duration: Duration

    public init(destination: URL, format: ExportFormat, documents: Int, bytes: Int64, duration: Duration) {
        self.destination = destination
        self.format = format
        self.documents = documents
        self.bytes = bytes
        self.duration = duration
    }
}

/// The lifecycle of one export.
nonisolated public enum ExportState: Hashable, Sendable {
    case idle
    case running(ExportProgress)
    case finished(ExportSummary)
    case failed(Problem)
    /// Cancelled by the person; the partial file is already gone.
    case cancelled

    public var isRunning: Bool {
        if case .running = self { return true }
        return false
    }
}

extension Duration {
    nonisolated var seconds: Double {
        let (seconds, attoseconds) = components
        return Double(seconds) + Double(attoseconds) / 1e18
    }
}
