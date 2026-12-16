import BSONCore
import BisonDomain
import BisonDriver
import Foundation
import Observation
import SuiteCore

/// State and intents of the Explain panel (EXP-01): runs `explain` (`executionStats`) for a find or a pipeline,
/// summarises it for the card, and keeps the raw server output for the JSON view.
///
/// Only the latest run may update state; cancelling keeps the previous result visible.
@Observable
public final class ExplainModel {
    public let namespace: MongoNamespace
    /// What was explained last; `rerun()` explains it again.
    public private(set) var target: ExplainTarget?
    /// What was asked to be explained, before stages that write were left out of `target`.
    private var requested: ExplainTarget?
    public private(set) var summary: Loadable<ExplainSummary> = .idle
    /// The raw explain behind the visible summary.
    public private(set) var raw: BSONDocument?
    /// True when the last run was cancelled by the user.
    public private(set) var wasCancelled = false

    /// The server-side time limit (the user's query setting): `executionStats` runs the query, so it takes as long.
    public let maxTimeMS: Int32
    private let client: any DatabaseClient
    private let locale: Locale
    private var lastSummary: ExplainSummary?
    private var generation = 0
    private var inFlight: Task<Void, Never>?

    public init(
        namespace: MongoNamespace, client: any DatabaseClient, maxTimeMS: Int32 = FindQuery.defaultMaxTimeMS,
        locale: Locale = .current
    ) {
        self.namespace = namespace
        self.client = client
        self.maxTimeMS = maxTimeMS
        self.locale = locale
    }

    public var isRunning: Bool { summary.isLoading }

    /// The raw explain as relaxed Extended JSON, for the JSON view.
    public var rawJSON: String { raw.map { EJSONText.string($0) } ?? "" }

    // MARK: Intents

    public func explain(_ target: ExplainTarget) async {
        requested = target
        self.target = Self.withoutWrites(target)
        await run()
    }

    /// `target` without the pipeline stages that write (`$out`, `$merge`, at any depth): `executionStats` runs the
    /// pipeline, and Bison never relies on the server skipping a write under explain. The stages left out are named
    /// in `omittedWriteStages`.
    static func withoutWrites(_ target: ExplainTarget) -> ExplainTarget {
        guard case .aggregate(let pipeline, let allowDiskUse) = target else { return target }
        return .aggregate(
            pipeline.filter { SafetyValidator.writeStages(in: [$0], database: "").isEmpty }, allowDiskUse: allowDiskUse)
    }

    /// The stages of the explained pipeline left out because they write (`$out`, `$merge`).
    public var omittedWriteStages: [String] {
        guard case .aggregate(let pipeline, _)? = requested else { return [] }
        return pipeline.filter { !SafetyValidator.writeStages(in: [$0], database: "").isEmpty }.compactMap(\.keys.first)
    }

    /// Explains the query bar's query as a whole (not one page): its limit, or none.
    public func explain(_ query: CompiledQuery) async {
        await explain(
            .find(
                FindQuery(
                    filter: query.filter, projection: query.projection, sort: query.sort, collation: query.collation,
                    skip: query.skip, limit: query.limit ?? 0, maxTimeMS: maxTimeMS)))
    }

    public func explain(pipeline: [BSONDocument], allowDiskUse: Bool = false) async {
        await explain(.aggregate(pipeline, allowDiskUse: allowDiskUse))
    }

    /// Explains the last target again (after creating an index, say).
    public func rerun() async {
        await run()
    }

    public func cancel() {
        inFlight?.cancel()
    }

    // MARK: Running

    private func run() async {
        guard let target else { return }
        inFlight?.cancel()
        generation += 1
        let current = generation
        summary = .loading(progress: nil)
        wasCancelled = false
        let task = Task { await perform(target, generation: current) }
        inFlight = task
        await task.value
    }

    private func perform(_ target: ExplainTarget, generation current: Int) async {
        do {
            let document = try await client.explain(target, in: namespace, maxTimeMS: maxTimeMS)
            try Task.checkCancellation()
            let result = await Self.summarize(document, locale: locale)
            guard current == generation else { return }
            raw = document
            lastSummary = result
            summary = .loaded(result)
        } catch is CancellationError {
            guard current == generation else { return }
            wasCancelled = true
            summary = lastSummary.map { .loaded($0) } ?? .idle
        } catch {
            guard current == generation else { return }
            summary = .failed(Problem.unexpected(error))
        }
    }

    /// Summaries of big (sharded, `$lookup`) explains walk large trees: off the main actor.
    @concurrent
    nonisolated static func summarize(_ document: BSONDocument, locale: Locale) async -> ExplainSummary {
        ExplainSummarizer.summarize(document, locale: locale)
    }
}

/// Presented as sheets: identity is the object.
extension ExplainModel: Identifiable {}
