import BSONCore
import BisonDomain
import Foundation
import SuiteCore
import Synchronization

/// One export run (IO-01): streams the source's results in batches from the database and hands each batch to an
/// `ExportFileWriter`, reporting progress after every batch. Runs off the main actor.
///
/// Cancelling the calling task stops the cursor (the stream checks for cancellation between batches) and the
/// temporary file is deleted, as it is when reading or writing fails: the destination is only ever replaced by a
/// complete file.
nonisolated public struct ExportJob: Sendable {
    public var client: any DatabaseClient
    public var namespace: MongoNamespace
    public var options: ExportOptions
    public var batchSize: Int
    public var clock: any Clock<Duration>
    /// Where the temporary file goes; nil = the system's item-replacement directory for the destination.
    package var temporaryDirectory: URL?

    /// Time limit for the exact count behind the progress bar of a filtered query; slower counts are skipped.
    static let countTimeLimitMS: Int32 = 2_000

    public init(
        client: any DatabaseClient, namespace: MongoNamespace, options: ExportOptions, batchSize: Int = 1_000,
        clock: any Clock<Duration> = ContinuousClock()
    ) {
        self.client = client
        self.namespace = namespace
        self.options = options
        self.batchSize = batchSize
        self.clock = clock
    }

    /// Exports to `destination`, replacing any existing file only when the whole export succeeded.
    @concurrent
    public func run(
        to destination: URL, progress: @escaping @Sendable (ExportProgress) async -> Void = { _ in }
    ) async throws -> ExportSummary {
        try validate()
        let elapsed = clock.stopwatch()
        let writer = ExportFileWriter(
            destination: destination, options: options, temporaryDirectory: temporaryDirectory)
        try await writer.open()

        // Metadata counts are instant, so the first progress report already has the total. An exact count of a
        // filtered query may be slow: it runs beside the export and fills the total in when (and if) it arrives.
        let total = TotalBox()
        var counting: Task<Void, Never>?
        if options.source.hasInstantTotal {
            total.set(await Self.cheapTotal(of: options.source, client: client, namespace: namespace))
        } else {
            counting = Task { [client, namespace, source = options.source] in
                total.set(await Self.cheapTotal(of: source, client: client, namespace: namespace))
            }
        }
        defer { counting?.cancel() }

        var written = 0
        var bytes: Int64 = 0
        func report() async {
            await progress(
                ExportProgress(
                    documentsWritten: written, totalDocuments: total.get(), bytesWritten: bytes,
                    elapsed: elapsed()))
        }
        do {
            await report()
            _ = try await client.stream(options.source.target, in: namespace, batchSize: batchSize) { batch in
                try Task.checkCancellation()
                bytes = try await writer.write(batch)
                written += batch.count
                await report()
            }
            try Task.checkCancellation()
            bytes = try await writer.commit()
        } catch {
            await writer.abort()
            throw error
        }
        return ExportSummary(
            destination: destination, format: options.format, documents: written, bytes: bytes,
            duration: elapsed())
    }

    /// Refuses exports that can't work, before any file is touched.
    func validate() throws(Problem) {
        if case .pipeline(let pipeline, _) = options.source,
            !SafetyValidator.writeStages(in: pipeline, database: namespace.database).isEmpty
        {
            throw Problem(
                title: String(localized: "exportJob.thisPipelineWritesData", defaultValue: "This pipeline writes data"),
                message: String(
                    localized: "exportJob.pipelinesWithOutOr",
                    defaultValue: "Pipelines with $out or $merge can't be exported."),
                recoverySuggestion: String(
                    localized: "exportJob.removeTheOutOr",
                    defaultValue: "Remove the $out or $merge stage and export the results instead.")
            )
        }
        if options.format == .csv, options.csvColumns.isEmpty {
            throw Problem(
                title: String(localized: "exportJob.noColumnsSelected", defaultValue: "No columns selected"),
                message: String(
                    localized: "exportJob.aCsvExportNeeds", defaultValue: "A CSV export needs at least one field."),
                recoverySuggestion: String(
                    localized: "exportJob.chooseTheFieldsTo", defaultValue: "Choose the fields to export."))
        }
    }

    /// The number of results when it's cheap to know: the metadata count for a whole collection or an unfiltered
    /// query (adjusted for skip and limit), a time-limited exact count for a filtered one, nothing for pipelines.
    static func cheapTotal(of source: ExportSource, client: any DatabaseClient, namespace: MongoNamespace) async
        -> Int64?
    {
        switch source {
        case .collection:
            return try? await client.estimatedCount(of: namespace)
        case .query(let query):
            // Counted under the query's collation, so a case-insensitive query's total matches what's exported.
            let matching: Int64? =
                query.filter.isEmpty
                ? try? await client.estimatedCount(of: namespace)
                : try? await client.count(
                    query.filter, in: namespace, collation: query.collation, maxTimeMS: countTimeLimitMS)
            guard let matching else { return nil }
            let afterSkip = max(0, matching - Int64(max(0, query.skip)))
            return query.limit > 0 ? min(afterSkip, Int64(query.limit)) : afterSkip
        case .pipeline:
            return nil
        }
    }
}

/// The total count, filled in by a side task while the export runs.
nonisolated private final class TotalBox: Sendable {
    private let value = Mutex<Int64?>(nil)
    func set(_ total: Int64?) { value.withLock { $0 = total } }
    func get() -> Int64? { value.withLock { $0 } }
}

extension ExportSource {
    /// Whether the total comes from collection metadata (or can't be known), so asking never waits on a scan.
    nonisolated var hasInstantTotal: Bool {
        if case .query(let query) = self { return query.filter.isEmpty }
        return true
    }
}

extension Clock where Duration == Swift.Duration {
    /// Time since the call, on this clock.
    nonisolated func stopwatch() -> @Sendable () -> Swift.Duration {
        let start = now
        return { start.duration(to: self.now) }
    }
}
