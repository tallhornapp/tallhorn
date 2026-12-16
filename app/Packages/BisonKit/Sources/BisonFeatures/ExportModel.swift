import BSONCore
import BisonDomain
import Foundation
import Observation
import SuiteCore

/// State and intents of the Export sheet (IO-01): choose the source, format and CSV columns, then export to a
/// file with progress and cancel. The work runs in an `ExportJob` off the main actor; this model only mirrors
/// its progress.
@Observable
public final class ExportModel {
    public let namespace: MongoNamespace
    public var options: ExportOptions
    /// The query the Documents tab ran, offered against the whole collection (IO-01; QA F-M10-1: the filter applied
    /// without a word, and the whole collection couldn't be chosen). Nil for a pipeline's results or no query.
    public let currentQuery: FindQuery?
    public private(set) var state: ExportState = .idle
    /// Fields found in a sample of the source, for the CSV column picker.
    public private(set) var availableColumns: Loadable<[String]> = .idle

    private let client: any DatabaseClient
    private let clock: any Clock<Duration>
    private let batchSize: Int
    /// Tests put temporary files somewhere they can inspect.
    package var temporaryDirectory: URL?
    private var task: Task<Void, Never>?

    public static let defaultColumnSampleSize = 1_000

    public init(
        client: any DatabaseClient, namespace: MongoNamespace, options: ExportOptions = ExportOptions(),
        batchSize: Int = 1_000, clock: any Clock<Duration> = ContinuousClock()
    ) {
        self.client = client
        self.namespace = namespace
        self.options = options
        self.batchSize = batchSize
        self.clock = clock
        currentQuery = if case .query(let query) = options.source { query } else { nil }
    }

    /// Whether the whole collection is exported rather than the current query's documents.
    public var exportsWholeCollection: Bool {
        get { options.source == .collection }
        set {
            guard let currentQuery, newValue != exportsWholeCollection, !state.isRunning else { return }
            options.source = newValue ? .collection : .query(currentQuery)
            // The columns were found in the other source's documents.
            availableColumns = .idle
        }
    }

    /// The current query on one line, as the sheet shows it: `{ status: 'paid' } · sort { at: -1 } · limit 100`.
    public var currentQueryText: String? {
        guard let query = currentQuery else { return nil }
        func text(_ document: BSONDocument) -> String { ShellSyntax.render(.document(document), style: .compact) }
        var parts = [text(query.filter)]
        if let sort = query.sort, !sort.isEmpty {
            parts.append(String(localized: "export.sortPart", defaultValue: "sort \(text(sort))"))
        }
        if let projection = query.projection, !projection.isEmpty {
            parts.append(String(localized: "export.projectPart", defaultValue: "project \(text(projection))"))
        }
        if query.skip > 0 { parts.append(String(localized: "export.skipPart", defaultValue: "skip \(query.skip)")) }
        if query.limit > 0 { parts.append(String(localized: "export.limitPart", defaultValue: "limit \(query.limit)")) }
        return parts.joined(separator: " · ")
    }

    /// e.g. `orders.ndjson`, for the save panel.
    public var suggestedFileName: String {
        "\(namespace.collection).\(options.format.fileExtension)"
    }

    /// Whether `start(to:)` can run with the current options.
    public var canStart: Bool {
        !state.isRunning && (options.format != .csv || !options.csvColumns.isEmpty)
    }

    /// Samples the source and lists its fields as dotted paths (`_id` first). Selects them all when no columns
    /// were chosen yet.
    public func loadColumns(sampleSize: Int = ExportModel.defaultColumnSampleSize) async {
        availableColumns = .loading(progress: nil)
        do {
            let sample = try await sampleDocuments(sampleSize)
            let columns = await Self.discoverColumns(in: sample)
            availableColumns = .loaded(columns)
            if options.csvColumns.isEmpty { options.csvColumns = columns }
        } catch {
            availableColumns = .failed(Problem.unexpected(error))
        }
    }

    private func sampleDocuments(_ size: Int) async throws -> [BSONDocument] {
        switch options.source {
        case .collection:
            return try await client.sample(size, in: namespace)
        case .query(var query):
            query.limit = query.limit > 0 ? min(query.limit, size) : size
            return try await client.find(query, in: namespace).documents
        case .pipeline(let pipeline, let allowDiskUse):
            guard SafetyValidator.writeStages(in: pipeline, database: namespace.database).isEmpty else { return [] }
            return try await client.aggregate(
                pipeline, in: namespace, options: AggregateOptions(allowDiskUse: allowDiskUse, limit: size))
        }
    }

    @concurrent
    private static func discoverColumns(in documents: [BSONDocument]) async -> [String] {
        CSVFlattener.discoverColumns(in: documents)
    }

    /// Turns one CSV column on or off. Chosen columns keep the order they were discovered in.
    public func setColumn(_ column: String, included: Bool) {
        if included {
            let available = availableColumns.value ?? []
            let chosen = options.csvColumns
            options.csvColumns = available.filter { $0 == column || chosen.contains($0) }
            if !available.contains(column) { options.csvColumns.append(column) }
        } else {
            options.csvColumns.removeAll { $0 == column }
        }
    }

    /// Turns every discovered column on, or all of them off.
    public func setAllColumns(included: Bool) {
        options.csvColumns = included ? (availableColumns.value ?? options.csvColumns) : []
    }

    /// Starts exporting to `url` (from the save panel). Ignored while an export is running.
    public func start(to url: URL) {
        guard !state.isRunning else { return }
        var job = ExportJob(client: client, namespace: namespace, options: options, batchSize: batchSize, clock: clock)
        job.temporaryDirectory = temporaryDirectory
        state = .running(ExportProgress())
        task = Task { await perform(job, to: url) }
    }

    /// Stops the export. The state becomes `.cancelled` once the partial file has been removed.
    public func cancel() {
        task?.cancel()
    }

    /// Waits for the current export (if any) to end.
    public func waitUntilFinished() async {
        await task?.value
    }

    private func perform(_ job: ExportJob, to url: URL) async {
        do {
            let summary = try await job.run(to: url) { [weak self] progress in
                await self?.update(progress)
            }
            state = .finished(summary)
        } catch {
            state = error is CancellationError || Task.isCancelled ? .cancelled : .failed(Problem.unexpected(error))
        }
        task = nil
    }

    private func update(_ progress: ExportProgress) {
        guard state.isRunning else { return }
        state = .running(progress)
    }
}

/// Presented as sheets: identity is the object.
extension ExportModel: Identifiable {}
