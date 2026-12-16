import BSONCore
import BisonDomain
import Foundation
import Observation
import SuiteCore

/// One stage's preview (AGG-02): the output of the pipeline up to that stage, on a sample.
public struct StagePreview {
    public var result: Loadable<[BSONDocument]>
    /// How long the preview aggregation took; nil until it finishes.
    public var duration: Duration?
    /// Write stages the preview left out (AGG-03), so the UI can say so.
    public var skippedWriteStages: [String]
    /// Not run, because this earlier stage (1-based) failed: its own error says why.
    public var blockedByStage: Int?

    public init(
        result: Loadable<[BSONDocument]>, duration: Duration? = nil, skippedWriteStages: [String] = [],
        blockedByStage: Int? = nil
    ) {
        self.result = result
        self.duration = duration
        self.skippedWriteStages = skippedWriteStages
        self.blockedByStage = blockedByStage
    }
}

/// The result of running the whole pipeline (AGG-04).
public struct AggregationResult {
    /// At most `AggregationModel.resultLimit` documents.
    public var documents: [BSONDocument]
    /// The pipeline returned more than `documents`.
    public var isTruncated: Bool
    public var duration: Duration
    /// Collections the run wrote to (`$out` / `$merge`); empty for read-only pipelines.
    public var writeTargets: [NamespaceReference]

    public init(
        documents: [BSONDocument], isTruncated: Bool = false, duration: Duration = .zero,
        writeTargets: [NamespaceReference] = []
    ) {
        self.documents = documents
        self.isTruncated = isTruncated
        self.duration = duration
        self.writeTargets = writeTargets
    }
}

/// State and intents of a collection's aggregation pipeline builder (AGG-01…04, AGG-07).
///
/// - Every edit schedules a debounced preview (`debounce`, 400 ms by default). A newer edit cancels the pending
///   or running preview; only the latest pass may update `previews`. Stages whose preview pipeline didn't
///   change keep their result instead of re-running.
/// - `runFull` runs the enabled stages without a sample. A pipeline with `$out`/`$merge` goes through
///   `ConfirmationPolicy` via `gate` (AGG-03); others run directly.
/// - Raw mode (AGG-07) edits the whole pipeline as text; leaving it requires the text to parse.
@Observable
public final class AggregationModel {
    public let namespace: MongoNamespace
    public private(set) var draft: PipelineDraft
    /// The stage whose editor and preview are focused.
    public var selectedStageID: UUID?
    /// Per-stage previews, by stage id. Disabled stages have none.
    public private(set) var previews: [UUID: StagePreview] = [:]
    /// Parse errors from the last preview pass or run, by stage id (to underline `range` in the body).
    public private(set) var stageErrors: [UUID: PipelineStageError] = [:]
    public var previewOptions: PipelinePreviewOptions {
        didSet {
            guard previewOptions != oldValue else { return }
            previewedPlans = [:]
            schedulePreview()
        }
    }
    /// When off, edits don't run previews; `refreshPreviews()` still does.
    public var isAutoPreviewEnabled = true {
        didSet {
            guard isAutoPreviewEnabled != oldValue else { return }
            if isAutoPreviewEnabled { schedulePreview() } else { cancelPreviews() }
        }
    }

    /// Full-run results (AGG-04).
    public private(set) var results: Loadable<AggregationResult> = .idle {
        didSet { resultsRevision += 1 }
    }
    /// Bumped whenever `results` changes, so a view can tell newer results from older ones (two runs can return
    /// the same number of documents).
    public private(set) var resultsRevision = 0
    /// True when the last run was cancelled by the user (the previous results, if any, stay visible).
    public private(set) var wasCancelled = false

    /// Raw pipeline text mode (AGG-07).
    public private(set) var isRawMode = false
    /// The raw editor's text; only meaningful in raw mode.
    public var rawText = ""
    /// Why the raw text doesn't parse (set when leaving raw mode or running from it fails).
    public private(set) var rawError: PipelineParseError?
    /// The text whose dropped comments the user was told about: switching again with it drops them.
    private var acceptedCommentLoss: String?

    /// Raised to move keyboard focus to the editor (Query ▸ Go to Query, QA F-M16-1).
    public private(set) var editorFocusRequest = 0
    /// Raised to move keyboard focus to the results (Query ▸ Go to Results).
    public private(set) var resultsFocusRequest = 0

    /// Per stage, so a stage that becomes the first one (another was removed) doesn't take focus by itself.
    public private(set) var stageFocusRequests: [UUID: Int] = [:]

    /// The raw editor, or the first stage's body in Stages mode.
    public func focusEditor() {
        editorFocusRequest += 1
        if !isRawMode, let first = draft.stages.first?.id { stageFocusRequests[first, default: 0] += 1 }
    }
    public func focusResults() { resultsFocusRequest += 1 }

    /// `$out`/`$merge` runs go through here (ConfirmationPolicy, CONN-17 read-only).
    public let gate: WriteGate
    /// The explain sheet, while it's open.
    public var presentedExplain: ExplainModel?
    /// The export sheet, held here (not by the view) so the workspace can tell when a disconnect stops it.
    public var presentedExport: ExportModel?
    /// Called when a full run starts, with the pipeline as raw text (query history).
    public var onRun: ((String) -> Void)?
    /// Called when a full run returns, with its pipeline text and result (history duration and count).
    public var onRunFinished: ((String, AggregationResult?) -> Void)?

    public static let defaultDebounce: Duration = .milliseconds(400)
    public static let defaultResultLimit = 1_000
    public static let previewMaxTimeMS: Int32 = 10_000

    /// The most documents a full run keeps.
    public let resultLimit: Int
    /// Server-side time limit for a full run.
    /// The server-side limit of each request; follows Settings ▸ General.
    public internal(set) var maxTimeMS: Int32

    let client: any DatabaseClient
    private let clock: any Clock<Duration>
    private let debounce: Duration
    private let parser: ShellParser
    private var previewTask: Task<Void, Never>?
    private var previewGeneration = 0
    /// The pipeline each loaded preview came from, to skip re-running unchanged stages.
    private var previewedPlans: [UUID: PipelinePreviewPlan] = [:]
    private var runTask: Task<Void, Never>?
    private var runGeneration = 0
    private var lastResult: AggregationResult?

    public init(
        namespace: MongoNamespace, client: any DatabaseClient, draft: PipelineDraft = PipelineDraft(),
        connection: ConnectionSafetyFlags = ConnectionSafetyFlags(),
        previewOptions: PipelinePreviewOptions = PipelinePreviewOptions(), resultLimit: Int = defaultResultLimit,
        maxTimeMS: Int32 = FindQuery.defaultMaxTimeMS, clock: any Clock<Duration> = ContinuousClock(),
        debounce: Duration = defaultDebounce, parser: ShellParser = ShellParser()
    ) {
        self.namespace = namespace
        self.client = client
        self.draft = draft
        self.gate = WriteGate(connection: connection)
        self.previewOptions = previewOptions
        self.resultLimit = max(resultLimit, 1)
        self.maxTimeMS = maxTimeMS
        self.clock = clock
        self.debounce = debounce
        self.parser = parser
        self.selectedStageID = draft.stages.first?.id
    }

    public func stage(_ id: UUID) -> PipelineStage? { draft[id] }

    /// The draft has `$out` or `$merge` among its enabled stages (the Run button can say it writes). In Text mode,
    /// the text as typed (QA F-M8-5: Run stayed "Run" there).
    public var writesToCollection: Bool {
        let stages =
            isRawMode
            ? ((try? PipelineDraft(rawText: rawText, parser: parser))?.enabledStages ?? []) : draft.enabledStages
        return stages.contains(where: \.isWriteStage)
    }

    /// The error a stage's preview got from the server (the stage's own; not one an earlier stage caused).
    public func previewProblem(for id: UUID) -> Problem? {
        guard let preview = previews[id], preview.blockedByStage == nil, case .failed(let problem) = preview.result
        else { return nil }
        return problem
    }

    // MARK: Editing (AGG-01)

    /// Adds a stage with the operator's template after `after` (at the end when nil) and selects it.
    @discardableResult
    public func addStage(_ operator: String = "$match", after: UUID? = nil) -> UUID {
        let stage = PipelineStage.template(`operator`)
        draft.insert(stage, after: after)
        selectedStageID = stage.id
        draftDidChange()
        return stage.id
    }

    public func removeStage(_ id: UUID) {
        guard let index = draft.index(of: id) else { return }
        draft.remove(id)
        if selectedStageID == id {
            let stages = draft.stages
            selectedStageID = stages.isEmpty ? nil : stages[min(index, stages.count - 1)].id
        }
        draftDidChange()
    }

    /// Reorders stages (drag and drop; `List.onMove` convention).
    public func moveStages(fromOffsets offsets: IndexSet, toOffset destination: Int) {
        draft.move(fromOffsets: offsets, toOffset: destination)
        draftDidChange()
    }

    public func setEnabled(_ enabled: Bool, for id: UUID) {
        guard draft[id]?.isEnabled == !enabled else { return }
        draft.setEnabled(enabled, for: id)
        draftDidChange()
    }

    public func setBody(_ body: String, for id: UUID) {
        guard let stage = draft[id], stage.body != body else { return }
        draft.setBody(body, for: id)
        draftDidChange()
    }

    public func setOperator(_ operator: String, for id: UUID) {
        guard let stage = draft[id], stage.operator != `operator` else { return }
        draft.setOperator(`operator`, for: id)
        draftDidChange()
    }

    /// Replaces the pipeline with saved text (a history entry). When it doesn't parse, raw mode opens on it with
    /// the error, so nothing is lost. Returns true when it parsed.
    ///
    /// - Parameter runsPreviews: false for text from outside Bison (a `tallhorn://` link): previews run the pipeline
    ///   on the server, so nothing runs until the user edits a stage or runs it.
    @discardableResult
    public func open(pipelineText text: String, runsPreviews: Bool = true) -> Bool {
        do throws(PipelineParseError) {
            draft = try PipelineDraft(rawText: text, parser: parser)
            selectedStageID = draft.stages.first?.id
            isRawMode = false
            rawError = nil
            draftDidChange(runsPreviews: runsPreviews)
            return true
        } catch {
            cancelPreviews()
            rawText = text
            rawError = error
            isRawMode = true
            return false
        }
    }

    private func draftDidChange(runsPreviews: Bool = true) {
        let ids = Set(draft.stages.map(\.id))
        previews = previews.filter { ids.contains($0.key) }
        previewedPlans = previewedPlans.filter { ids.contains($0.key) }
        stageErrors = stageErrors.filter { ids.contains($0.key) }
        if runsPreviews { schedulePreview() } else { cancelPreviews() }
    }

    // MARK: Raw mode (AGG-07)

    /// Switches between the stage list and raw text. Entering renders the draft; leaving parses the text and
    /// fails (staying in raw mode, with `rawError` set) when it doesn't parse. Returns whether the mode changed.
    @discardableResult
    public func setRawMode(_ raw: Bool) -> Bool {
        guard raw != isRawMode else { return true }
        if raw {
            cancelPreviews()
            rawText = draft.rawText
            rawError = nil
            isRawMode = true
            return true
        }
        // Notes and half-stages in comments can't become stages (QA F-M8-6: they vanished without a word): say so
        // once, at the first one; switching again with the same text drops them.
        let dropped = PipelineDraft.droppedComments(
            in: rawText, parser: parser, restoring: draft.stages.filter { !$0.isEnabled })
        if let first = dropped.first, acceptedCommentLoss != rawText {
            guard applyRawText(keepingRawText: true) else { return false }
            acceptedCommentLoss = rawText
            rawError = PipelineParseError(
                message: String(
                    localized: "aggregation.commentsWouldBeLost",
                    defaultValue:
                        "Stages keep only commented-out stages, so this comment and any like it would be lost. Choose Stages again to drop them, or edit the text."
                ), range: first)
            return false
        }
        guard applyRawText() else { return false }
        acceptedCommentLoss = nil
        isRawMode = false
        draftDidChange()
        return true
    }

    /// Parses `rawText` into the draft, keeping stage ids by position (so selection and cached previews
    /// survive a round trip), and the draft's disabled stages even where their body doesn't parse yet.
    /// - Parameter keepingRawText: only check that it parses (setting `rawError` when not), leaving the draft as is.
    private func applyRawText(keepingRawText: Bool = false) -> Bool {
        do throws(PipelineParseError) {
            if keepingRawText {
                _ = try PipelineDraft(
                    rawText: rawText, parser: parser, restoring: draft.stages.filter { !$0.isEnabled })
                return true
            }
            var parsed = try PipelineDraft(
                rawText: rawText, parser: parser, restoring: draft.stages.filter { !$0.isEnabled })
            for index in parsed.stages.indices where index < draft.stages.count {
                parsed.stages[index].id = draft.stages[index].id
            }
            draft = parsed
            rawError = nil
            if selectedStageID.flatMap({ draft[$0] }) == nil { selectedStageID = draft.stages.first?.id }
            return true
        } catch {
            rawError = error
            return false
        }
    }

    // MARK: Previews (AGG-02, AGG-03)

    /// Runs the previews after the debounce, cancelling any pending or running pass.
    private func schedulePreview() {
        guard isAutoPreviewEnabled, !isRawMode else {
            // Nothing takes over from the cancelled pass, so its unfinished previews must stop loading here.
            cancelPreviews()
            return
        }
        previewTask?.cancel()
        previewGeneration += 1
        let current = previewGeneration
        let clock = clock
        let debounce = debounce
        previewTask = Task { [weak self] in
            do { try await clock.sleep(for: debounce) } catch { return }
            await self?.performPreviews(generation: current)
        }
    }

    /// Runs the previews now.
    public func refreshPreviews() async {
        previewTask?.cancel()
        previewGeneration += 1
        let current = previewGeneration
        let task = Task { await performPreviews(generation: current) }
        previewTask = task
        await task.value
    }

    /// Stops pending and running previews; unfinished ones go back to idle.
    public func cancelPreviews() {
        previewTask?.cancel()
        previewGeneration += 1
        for (id, preview) in previews where preview.result.isLoading {
            previews[id] = StagePreview(result: .idle, skippedWriteStages: preview.skippedWriteStages)
        }
    }

    /// Waits for the pending preview pass (tests).
    package func waitForPendingPreview() async {
        await previewTask?.value
    }

    private func performPreviews(generation current: Int) async {
        let draft = draft
        stageErrors = Dictionary(draft.errors(parser: parser).map { ($0.stageID, $0) }) { first, _ in first }
        var earlierError: Int?
        for (offset, stage) in draft.stages.enumerated() {
            guard current == previewGeneration else { return }
            guard stage.isEnabled else {
                previews[stage.id] = nil
                previewedPlans[stage.id] = nil
                continue
            }
            if let earlier = earlierError {
                previews[stage.id] = StagePreview(
                    result: .failed(Self.earlierStageProblem(earlier)), blockedByStage: earlier)
                previewedPlans[stage.id] = nil
                continue
            }
            switch draft.previewPlan(through: stage.id, options: previewOptions, parser: parser) {
            case .failure(let error)?:
                earlierError = offset + 1
                previews[stage.id] = StagePreview(
                    result: .failed(
                        Problem(
                            title: String(
                                localized: "aggregation.thisStageHasAn", defaultValue: "This stage has an error"),
                            message: error.message)))
                previewedPlans[stage.id] = nil
            case .success(let plan)?:
                if previewedPlans[stage.id] == plan, previews[stage.id]?.result.value != nil { continue }
                // A stage the server refuses fails every preview after it the same way (QA F-M8-1): those wait.
                if await !preview(stage.id, plan: plan, generation: current) { earlierError = offset + 1 }
            case nil:
                continue
            }
        }
    }

    /// Returns false when the server refused the preview.
    private func preview(_ id: UUID, plan: PipelinePreviewPlan, generation current: Int) async -> Bool {
        previews[id] = StagePreview(result: .loading(progress: nil), skippedWriteStages: plan.skippedWriteStages)
        let options = AggregateOptions(maxTimeMS: Self.previewMaxTimeMS, limit: max(previewOptions.resultLimit, 1))
        do {
            var documents: [BSONDocument] = []
            let elapsed = try await clock.measure {
                documents = try await client.aggregate(plan.pipeline, in: namespace, options: options)
            }
            guard current == previewGeneration else { return true }
            previews[id] = StagePreview(
                result: .loaded(documents), duration: elapsed, skippedWriteStages: plan.skippedWriteStages)
            previewedPlans[id] = plan
            return true
        } catch is CancellationError {
            return true
        } catch {
            guard current == previewGeneration else { return true }
            previews[id] = StagePreview(
                result: .failed(Problem.unexpected(error)), skippedWriteStages: plan.skippedWriteStages)
            previewedPlans[id] = nil
            return false
        }
    }

    static func earlierStageProblem(_ number: Int) -> Problem {
        Problem(
            title: String(localized: "aggregation.anEarlierStageHas", defaultValue: "An earlier stage has an error"),
            message: String(
                localized: "aggregation.fixStageToSee", defaultValue: "Fix stage \(number) to see this preview."))
    }

    // MARK: Full run (AGG-03, AGG-04)

    /// Runs the whole pipeline (⌘R). From raw mode the text is parsed first. With `$out`/`$merge` it asks for
    /// confirmation through `gate` (typed on production); otherwise it runs at once.
    public func runFull(allowDiskUse: Bool = false) async {
        // A run that writes isn't replaced by another: stopping `$merge`/`$out` partway leaves its target partly
        // written. Cancel it explicitly (which says so) first.
        guard !isRunningWrite else { return }
        if isRawMode {
            guard applyRawText() else { return }
            draftDidChange()
        }
        let pipeline: [BSONDocument]
        switch draft.compile(parser: parser) {
        case .failure(let failure):
            stageErrors = Dictionary(failure.errors.map { ($0.stageID, $0) }) { first, _ in first }
            results = .failed(
                Problem(
                    title: String(
                        localized: "aggregation.thePipelineHasErrors", defaultValue: "The pipeline has errors"),
                    message: failure.errors.first?.message ?? "",
                    recoverySuggestion: String(
                        localized: "aggregation.fixTheHighlightedStages",
                        defaultValue: "Fix the highlighted stages and run again.")))
            return
        case .success(let compiled):
            pipeline = compiled
        }
        let text = draft.rawText
        let writes = SafetyValidator.writeStages(in: pipeline, database: namespace.database)
        let options = AggregateOptions(allowDiskUse: allowDiskUse, maxTimeMS: maxTimeMS, limit: resultLimit + 1)
        guard !writes.isEmpty else {
            await execute(pipeline, text: text, options: options, writes: [])
            return
        }
        await gate.request(.aggregate(namespace, pipeline: pipeline, writeStagesAllowed: true)) { [weak self] in
            await self?.execute(pipeline, text: text, options: options, writes: writes)
        }
    }

    /// Stops the running aggregation; the previous results stay visible.
    public func cancelRun() {
        runTask?.cancel()
    }

    /// The collections the running aggregation writes to (`$out`/`$merge`); empty when nothing that writes is running.
    public private(set) var runningWriteTargets: [NamespaceReference] = []

    /// Whether a run that writes is in progress: Run stays off until it finishes or is cancelled.
    public var isRunningWrite: Bool { !runningWriteTargets.isEmpty }

    private func execute(
        _ pipeline: [BSONDocument], text: String, options: AggregateOptions, writes: [NamespaceReference]
    ) async {
        runTask?.cancel()
        runGeneration += 1
        let current = runGeneration
        results = .loading(progress: nil)
        wasCancelled = false
        onRun?(text)
        runningWriteTargets = writes
        let task = Task { await perform(pipeline, text: text, options: options, writes: writes, generation: current) }
        runTask = task
        await task.value
        if current == runGeneration { runningWriteTargets = [] }
    }

    private func perform(
        _ pipeline: [BSONDocument], text: String, options: AggregateOptions, writes: [NamespaceReference],
        generation current: Int
    ) async {
        do {
            var documents: [BSONDocument] = []
            let elapsed = try await clock.measure {
                documents = try await client.aggregate(pipeline, in: namespace, options: options)
            }
            guard current == runGeneration else { return }
            let result = AggregationResult(
                documents: Array(documents.prefix(resultLimit)), isTruncated: documents.count > resultLimit,
                duration: elapsed, writeTargets: writes)
            lastResult = result
            results = .loaded(result)
            onRunFinished?(text, result)
        } catch is CancellationError {
            guard current == runGeneration else { return }
            wasCancelled = true
            // A write stage may have written part of its output before the server stopped: say so, whatever
            // results were on screen before.
            results =
                writes.isEmpty
                ? lastResult.map { .loaded($0) } ?? .failed(Self.cancelledProblem)
                : .failed(Self.cancelledWriteProblem(writes))
            onRunFinished?(text, nil)
        } catch {
            guard current == runGeneration else { return }
            results = .failed(Problem.unexpected(error))
            onRunFinished?(text, nil)
        }
    }

    static let cancelledProblem = Problem(
        title: String(localized: "aggregation.aggregationCancelled", defaultValue: "Aggregation cancelled"),
        message: String(
            localized: "aggregation.thePipelineWasStopped",
            defaultValue: "The pipeline was stopped before it returned any documents."),
        recoverySuggestion: String(
            localized: "aggregation.runItAgainOr",
            defaultValue: "Run it again, or add a $match stage so it finishes sooner."))

    /// A run with `$out`/`$merge` that was stopped: its target may hold part of the output.
    static func cancelledWriteProblem(_ writes: [NamespaceReference]) -> Problem {
        let targets = writes.compactMap(\.namespace?.description).joined(separator: ", ")
        return Problem(
            title: String(localized: "aggregation.writeStopped", defaultValue: "The aggregation was stopped"),
            message: targets.isEmpty
                ? String(
                    localized: "aggregation.writeStoppedMessageNoTarget",
                    defaultValue: "It may already have written part of its output.")
                : String(
                    localized: "aggregation.writeStoppedMessage",
                    defaultValue: "It may already have written part of its output to \(targets)."),
            recoverySuggestion: String(
                localized: "aggregation.writeStoppedRecovery",
                defaultValue: "Check that collection before you run the pipeline again."))
    }

    // MARK: Autocomplete

    /// The sampled schema that feeds stage autocomplete; nil until sampled (or when sampling failed).
    public private(set) var schema: CollectionSchema?
    private var isSamplingSchema = false

    /// Samples the collection once for field-path completion.
    public func loadSchemaIfNeeded() async {
        guard schema == nil, !isSamplingSchema else { return }
        isSamplingSchema = true
        defer { isSamplingSchema = false }
        schema = try? await SchemaInference.sample(namespace, using: client)
    }

    /// Suggestions for a stage body at `cursor` (UTF-16). `$match` completes like the query bar's filter,
    /// `$sort` like its sort, and `$project`/`$addFields`/`$set` offer field names as keys. Field names come from
    /// the collection's schema, so they fit the collection's documents rather than an earlier stage's output.
    public func suggestions(forStage id: UUID, text: String, cursor: Int) -> [CompletionItem] {
        guard let stage = draft[id] else { return [] }
        let kind: QueryFieldKind? =
            switch stage.operator {
            case "$match": .filter
            case "$sort": .sort
            case "$project", "$addFields", "$set": .projection
            default: nil
            }
        guard let kind else { return [] }
        return QueryCompletion.suggestions(in: text, cursor: cursor, field: kind, schema: schema)
    }
}

extension AggregationModel {
    /// An explain of the enabled pipeline (EXP-01); nil when it doesn't compile.
    public func makeExplain() -> ExplainModel? {
        guard compiledPipeline != nil else { return nil }
        return ExplainModel(namespace: namespace, client: client, maxTimeMS: maxTimeMS)
    }

    /// The toolbar's Explain button: shows the explain sheet and explains the pipeline in it (nothing when the
    /// pipeline doesn't compile).
    public func explainPipeline(allowDiskUse: Bool = false) async {
        guard let explain = makeExplain(), let pipeline = compiledPipeline else { return }
        presentedExplain = explain
        await explain.explain(pipeline: pipeline, allowDiskUse: allowDiskUse)
    }

    /// The compiled enabled pipeline, for explain and export. In raw mode it's the text being edited.
    public var compiledPipeline: [BSONDocument]? {
        var source = draft
        if isRawMode {
            guard let parsed = try? PipelineDraft(rawText: rawText) else { return nil }
            source = parsed
        }
        if case .success(let pipeline) = source.compile() { return pipeline }
        return nil
    }

    /// An export of the pipeline's results (IO-01); nil when it doesn't compile or writes to a collection.
    public func makeExport() -> ExportModel? {
        guard let pipeline = compiledPipeline, !writesToCollection else { return nil }
        return ExportModel(client: client, namespace: namespace, options: ExportOptions(source: .pipeline(pipeline)))
    }

    public func beginExport() { presentedExport = makeExport() }
}
