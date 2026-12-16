import BSONCore
import BisonDomain
import BisonScript
import Foundation
import Observation
import SuiteCore
import Synchronization

/// The Query Builder (QRY-09, QRY-10): an editor for single queries and whole scripts on any connection, their
/// console and results, and saved queries (QRY-05). Opened from the top of the sidebar; agents can fill it in and run
/// single queries (MCP), never scripts.
@Observable
public final class QueryBuilderModel {
    /// Where the query runs. The text may name its own collection (`db.orders.find()`), which wins over `collection`.
    public struct Target: Hashable, Sendable {
        public var connectionID: UUID?
        public var database: String?
        public var collection: String?

        public init(connectionID: UUID? = nil, database: String? = nil, collection: String? = nil) {
            self.connectionID = connectionID
            self.database = database
            self.collection = collection
        }
    }

    /// Where queries run. Assigning a whole target (opening a saved query, an agent's request) sets all three as
    /// given; the pickers go through `connectionChoice` and `databaseChoice`, which clear what no longer applies.
    public var target = Target() {
        didSet { targetInitiator = ConnectInitiator.current }
    }
    /// Who chose the target: listing its databases connects on their behalf (an agent's choice never gets a question
    /// about an SSH server's key asked, CONN-16).
    private var targetInitiator = ConnectInitiator.user

    /// The connection picker. Another connection has other databases, so choosing one clears the database and
    /// collection.
    public var connectionChoice: UUID? {
        get { target.connectionID }
        set { if newValue != target.connectionID { target = Target(connectionID: newValue) } }
    }

    /// The database picker. Another database has other collections, so choosing one clears the collection.
    public var databaseChoice: String? {
        get { target.database }
        set {
            if newValue != target.database { target = Target(connectionID: target.connectionID, database: newValue) }
        }
    }

    public var text = "" {
        didSet { if text != oldValue { error = nil } }
    }
    /// A parse or target error for the editor to show (with its offset for the underline).
    public private(set) var error: QueryStatementError?
    public private(set) var result: Loadable<QueryResult> = .idle {
        didSet { revision += 1 }
    }
    /// Bumps whenever `result` changes, so views rebuild their grid or JSON once per change.
    public private(set) var revision = 0
    public var viewMode: DocumentsViewMode = .table
    public private(set) var duration: Duration?
    /// The namespace the shown results came from.
    public private(set) var resultNamespace: MongoNamespace?
    /// The connection the shown results came from; Show More reads the next page there, whatever the target is now.
    private var resultConnectionID: UUID?
    /// The connection of the run in progress (a script's last query is shown and paged from it).
    private var runConnectionID: UUID?
    /// The results `revision` a Show More is reading the next page for.
    private var pageRevision: Int?
    /// Show More is reading a page for the results on screen.
    public var isLoadingMore: Bool { pageRevision == revision }

    /// The output pane's tabs: what a run printed and did, and the last query's results.
    public enum OutputTab: String, Hashable, Sendable, CaseIterable {
        case console, results
    }

    public var outputTab: OutputTab = .results
    /// The last run's console: `print` output, each database call, errors.
    public private(set) var console: [ConsoleEntry] = []
    /// Asks the user about a running script's writes (the sheet shows `pending`).
    public private(set) var scriptGate: WriteGate?
    /// How the last script run ended, for the status bar when it left nothing in Results.
    public enum ScriptOutcome: Hashable, Sendable {
        case finished(Duration)
        case failed
        case cancelled
    }

    public private(set) var scriptOutcome: ScriptOutcome?
    private let consoleBuffer = ConsoleBuffer()
    /// The running script's note of a write a cancel interrupted (see `ScriptEnvironment.writeInterrupted`).
    private var scriptInterruption: InterruptedWrite?
    /// The last script was cancelled while a write was on its way: it may have been applied.
    private var cancelledDuringWrite = false
    /// The warning of a script that a new run cancelled during a write, for the new run's console (which replaces the
    /// one that said so).
    private var carriedWarning: String?

    /// Every saved query, loaded from the store.
    public private(set) var savedQueries: [SavedQuery] = []
    public var search = ""
    /// The saved query the editor was opened from; Save updates it.
    public private(set) var current: SavedQuery?
    public private(set) var problem: Problem?

    private let workspace: WorkspaceModel
    private let store: any SavedQueryStore
    private let now: @Sendable () -> Date
    private let clock: any Clock<Duration>
    /// Cancelled scripts still looping (process-wide in the app; injected so tests don't see each other's).
    private let abandonedRuns: @Sendable () -> Int
    /// The run in progress (nil when idle) and how to cancel it.
    private var runID: Int?
    /// The run a closed connection stopped, and why: said again once that run has unwound (QA review R2).
    private var stoppedByDisconnect: (run: Int, problem: Problem)?
    private var cancelCurrent: (() -> Void)?
    private var runCounter = 0
    /// The last run started, finished or not; the next one waits for it.
    private var tail: Task<Void, Never>?
    private var lastStatement: QueryStatement?

    public init(
        workspace: WorkspaceModel, store: any SavedQueryStore, clock: any Clock<Duration> = ContinuousClock(),
        now: @escaping @Sendable () -> Date = { Date() },
        abandonedRuns: @escaping @Sendable () -> Int = { ScriptEngine.abandonedRuns }
    ) {
        self.abandonedRuns = abandonedRuns
        self.workspace = workspace
        self.store = store
        self.clock = clock
        self.now = now
        workspace.observeDisconnects { [weak self] id in self?.connectionClosed(id) }
    }

    /// The run's connection closed: it can't go on, and saying so beats waiting for its time limit and then blaming the
    /// query (QA F-M18-1).
    func connectionClosed(_ id: UUID) {
        guard let run = runID, runConnectionID == id else { return }
        let name = workspace.node(id)?.profile.name ?? ""
        cancel()
        let problem =
            Problem(
                title: String(localized: "queryBuilder.disconnected", defaultValue: "“\(name)” was disconnected"),
                message: String(
                    localized: "queryBuilder.disconnectedMessage",
                    defaultValue: "The query stopped when its connection closed."),
                recoverySuggestion: String(
                    localized: "queryBuilder.disconnectedSuggestion",
                    defaultValue: "Connect again and run it once more."))
        result = .failed(problem)
        // The cancelled run still unwinds and would say "Cancelled" (or the closed pool's error) over this.
        stoppedByDisconnect = (run, problem)
    }

    // MARK: Target

    public var connections: [ConnectionNode] { workspace.connections }

    public var databases: [String] {
        guard let id = target.connectionID else { return [] }
        return workspace.node(id)?.databases.map(\.info.name) ?? []
    }

    public var collections: [String] {
        guard let id = target.connectionID, let database = target.database,
            let node = workspace.node(id)?.databases.first(where: { $0.info.name == database }),
            case .loaded(let collections) = node.collections
        else { return [] }
        return collections.map(\.name)
    }

    /// Connects the chosen connection (so its databases can be listed) and lists the chosen database's collections.
    public func loadTargetLists() async {
        guard let id = target.connectionID else { return }
        await workspace.connect(id, initiator: targetInitiator)
        if let database = target.database { await workspace.loadCollections(database: database, connection: id) }
    }

    /// The saved query or target as a sentence for the window, e.g. "Local · shop.orders".
    public var targetDescription: String? {
        guard let id = target.connectionID, let node = workspace.node(id) else { return nil }
        let namespace = [target.database, target.collection].compactMap { $0 }.joined(separator: ".")
        return namespace.isEmpty ? node.profile.name : "\(node.profile.name) · \(namespace)"
    }

    // MARK: Running

    /// Raised to move keyboard focus to the editor (Query ▸ Go to Query, QA F-M16-1).
    public private(set) var editorFocusRequest = 0
    /// Raised to move keyboard focus to the results (Query ▸ Go to Results).
    public private(set) var resultsFocusRequest = 0

    public func focusEditor() { editorFocusRequest += 1 }
    public func focusResults() { resultsFocusRequest += 1 }

    public var isRunning: Bool { runID != nil }

    /// Parses and runs the text on the target, both as they are now. Replaces a read in progress, but never a
    /// script or a writing pipeline: stopping one between its writes and starting it again would apply the first
    /// writes twice. Those are stopped with Cancel, which says when a write was under way.
    public func run() {
        guard !(isRunning && scriptGate != nil) else { return }
        let text = text
        let target = target
        start { model in await model.execute(text, on: target) }
    }

    /// Waits until every run started so far has finished, a cancelled one included (tests).
    public func runsFinished() async { await tail?.value }

    /// Runs and waits (tests).
    public func runAndWait() async {
        let text = text
        let target = target
        await start { model in await model.execute(text, on: target) }.value
    }

    /// Why an agent's run didn't produce results.
    public enum AgentRunFailure: Error, Hashable, Sendable {
        /// Not something agents may run here, or no collection to run it on.
        case refused(String)
        case failed(Problem)
        /// The connection didn't open, in words written for agents (its SSH tunnel's problems aren't theirs to read,
        /// MCP-36).
        case connectionFailed(String)
        case cancelled
    }

    /// Runs one read-only statement for an agent (MCP `open_query_in_builder`): the statement and target the agent
    /// sent, never the editor's text (which the user may change meanwhile), and never a script or a write.
    public func runForAgent(_ statement: QueryStatement, on target: Target) async throws(AgentRunFailure) -> (
        result: QueryResult, duration: Duration?
    ) {
        guard !statement.writesData else {
            // Agent-facing text stays English (MCP output).
            throw .refused("Agents can't run pipelines that write ($out or $merge).")
        }
        let outcome = await start { model in
            model.beginRun(on: target)
            // An agent's run never asks the user about an SSH server's key (CONN-16).
            return await model.executeStatement(statement, on: target, initiator: .agent)
        }.value
        switch outcome {
        case .loaded(let result, let duration)?: return (result, duration)
        case .refused(let message)?: throw .refused(message)
        case .failed(let problem)?: throw .failed(problem)
        case .connectionFailed(let agentText)?: throw .connectionFailed(agentText)
        case .cancelled?, .noResults?, nil: throw .cancelled
        }
    }

    public func cancel() {
        let wasScript = scriptGate != nil
        // A script's engine says, as it's cancelled, whether a write was in flight (and logs a warning).
        cancelCurrent?()
        cancelCurrent = nil
        runID = nil
        scriptGate?.cancel()
        if scriptInterruption?.warning != nil { cancelledDuringWrite = true }
        if case .loading = result {
            result = .idle
            if wasScript {
                scriptOutcome = .cancelled
                append(.warning, String(localized: "queryBuilder.scriptCancelled", defaultValue: "Cancelled."))
            }
        }
    }

    /// Starts `body` once the previous run (even a cancelled one still unwinding) has finished, so two runs never
    /// change the console or results at the same time. Returns nil when it was replaced before it started.
    @discardableResult
    private func start<Value: Sendable>(_ body: @escaping (QueryBuilderModel) async -> Value) -> Task<Value?, Never> {
        cancelCurrent?()
        scriptGate?.cancel()
        let previous = tail
        runCounter += 1
        let id = runCounter
        let task = Task { [weak self] () -> Value? in
            await previous?.value
            guard let self, !Task.isCancelled else { return nil }
            let value = await body(self)
            if self.runID == id {
                self.runID = nil
                self.cancelCurrent = nil
            }
            if let stopped = self.stoppedByDisconnect, stopped.run == id {
                self.stoppedByDisconnect = nil
                self.result = .failed(stopped.problem)
            }
            return value
        }
        runID = id
        cancelCurrent = { task.cancel() }
        tail = Task { _ = await task.value }
        return task
    }

    private func beginRun(on target: Target) {
        error = nil
        scriptOutcome = nil
        cancelledDuringWrite = false
        console = []
        consoleBuffer.reset()
        runConnectionID = target.connectionID
        // This run cancelled a script during a write, and its console replaces the one that said so.
        if let carried = carriedWarning {
            carriedWarning = nil
            append(
                .warning,
                String(localized: "queryBuilder.previousRunWarning", defaultValue: "Previous run: \(carried)"))
        }
    }

    private func execute(_ text: String, on target: Target) async {
        beginRun(on: target)
        // One statement runs as before (and is what agents may run); anything else is a script.
        guard let statement = try? QueryStatementParser.parse(text) else {
            await executeScript(text, on: target)
            return
        }
        _ = await executeStatement(statement, on: target)
    }

    enum StatementOutcome: Sendable {
        case loaded(QueryResult, Duration)
        case refused(String)
        case failed(Problem)
        /// The connection didn't open, in words for agents (see `AgentRunFailure.connectionFailed`).
        case connectionFailed(String)
        case cancelled
        /// A write pipeline ran (or was declined); nothing to show in Results.
        case noResults
    }

    private func executeStatement(
        _ statement: QueryStatement, on target: Target, initiator: ConnectInitiator = .user
    ) async -> StatementOutcome {
        let resolved: (namespace: MongoNamespace, client: any DatabaseClient)
        switch await resolve(statement, on: target, initiator: initiator) {
        case .success(let value): resolved = value
        case .failure(.refused(let message)): return .refused(message)
        case .failure(.failed(let problem)): return .failed(problem)
        case .failure(.connectionFailed(let agentText)): return .connectionFailed(agentText)
        case .failure(.cancelled): return .cancelled
        }
        if statement.writesData {
            await runWritePipeline(statement, in: resolved.namespace, client: resolved.client, target: target)
            return .noResults
        }
        result = .loading(progress: nil)
        let elapsed = clock.stopwatch()
        do {
            let value = try await runner.run(statement, in: resolved.namespace, client: resolved.client)
            try Task.checkCancellation()
            lastStatement = statement
            resultNamespace = resolved.namespace
            resultConnectionID = target.connectionID
            let time = elapsed()
            duration = time
            result = .loaded(value)
            append(.call, "\(resolved.namespace): \(status)")
            outputTab = .results
            return .loaded(value, time)
        } catch is CancellationError {
            result = .idle
            return .cancelled
        } catch let refusal as QueryRunner.Refusal {
            error = QueryStatementError(message: refusal.message, offset: 0)
            result = .idle
            return .refused(refusal.message)
        } catch {
            let problem = Problem.unexpected(error)
            result = .failed(problem)
            return .failed(problem)
        }
    }

    /// A single pipeline with `$out`/`$merge`: confirmed like a script's write, run once, reported in the console.
    private func runWritePipeline(
        _ statement: QueryStatement, in namespace: MongoNamespace, client: any DatabaseClient, target: Target
    ) async {
        guard case .aggregate(_, let pipeline) = statement, let id = target.connectionID,
            let profile = workspace.node(id)?.profile
        else { return }
        let gate = WriteGate(connection: ConnectionSafetyFlags(profile))
        scriptGate = gate
        defer { if scriptGate === gate { scriptGate = nil } }
        outputTab = .console
        result = .loading(progress: nil)
        let elapsed = clock.stopwatch()
        do {
            try await gate.approve(.aggregate(namespace, pipeline: pipeline, writeStagesAllowed: true))
            try Task.checkCancellation()
            _ = try await client.aggregate(
                pipeline, in: namespace, options: AggregateOptions(maxTimeMS: workspace.queryDefaults().maxTimeMS))
            duration = elapsed()
            append(
                .info,
                String(
                    localized: "queryBuilder.pipelineRan", defaultValue: "\(namespace.description): the pipeline ran."))
            result = .idle
        } catch let declined as WriteDeclined {
            // The script wording ("…so the script stopped") doesn't fit a single statement.
            let message =
                declined.wasCancelled
                ? String(
                    localized: "queryBuilder.pipelineCancelled",
                    defaultValue: "The pipeline didn't run: the write was cancelled.")
                : declined.message
            append(.error, message)
            error = QueryStatementError(message: message, offset: 0)
            result = .idle
        } catch is CancellationError {
            append(.warning, String(localized: "queryBuilder.scriptCancelled", defaultValue: "Cancelled."))
            result = .idle
        } catch {
            result = .failed(Problem.unexpected(error))
        }
    }

    // MARK: Scripts (QRY-10)

    /// How many cancelled scripts may still be looping before Bison refuses to start another.
    static let abandonedRunLimit = 3

    private func executeScript(_ text: String, on target: Target) async {
        let abandoned = abandonedRuns()
        guard abandoned < Self.abandonedRunLimit else {
            error = QueryStatementError(
                message: String(
                    localized: "queryBuilder.tooManyAbandoned",
                    defaultValue:
                        "\(abandoned) cancelled scripts are still running JavaScript loops. Quit and reopen Tallhorn to stop them before running another script."
                ), offset: 0)
            return
        }
        guard let resolved = await resolveScript(on: target) else { return }
        let gate = WriteGate(connection: ConnectionSafetyFlags(resolved.profile))
        scriptGate = gate
        defer { if scriptGate === gate { scriptGate = nil } }
        result = .loading(progress: nil)
        outputTab = .console
        if abandoned > 0 {
            append(
                .warning,
                String(
                    localized: "queryBuilder.abandonedRunning",
                    defaultValue:
                        "A cancelled script is still running a JavaScript loop in the background; it stops when the loop ends."
                ))
        }
        let defaults = workspace.queryDefaults()
        let buffer = consoleBuffer
        // The first write of each kind to each collection in a run always asks, even where the policy wouldn't: a
        // script can write in a loop, and the user should see what it does, and where, before it does it.
        let asked = AskedWrites()
        var environment = ScriptEnvironment(
            client: resolved.client, database: resolved.database, maxTimeMS: defaults.maxTimeMS,
            confirm: { @MainActor operation, affected in
                do throws(WriteDeclined) {
                    try await gate.approve(operation, affectedCount: affected, alwaysAsk: asked.mustAsk(operation))
                } catch {
                    throw ScriptError(message: error.message)
                }
                // Only an approved write counts as asked: a declined one ends the run anyway.
                asked.approved(operation)
            },
            log: { [weak self] kind, text in
                if buffer.add(kind, text) {
                    DispatchQueue.main.async { MainActor.assumeIsolated { self?.flushConsole() } }
                }
            })
        let interruption = InterruptedWrite()
        environment.writeInterrupted = { warning in interruption.note(warning) }
        scriptInterruption = interruption
        defer { if scriptInterruption === interruption { scriptInterruption = nil } }
        let elapsed = clock.stopwatch()
        do {
            let outcome = try await ScriptEngine.run(text, environment: environment)
            flushConsole()
            try await show(outcome, client: resolved.client)
            duration = elapsed()
            scriptOutcome = .finished(elapsed())
            append(
                .info,
                String(localized: "queryBuilder.scriptFinished", defaultValue: "Finished in \(Self.format(elapsed()))"))
            outputTab = result.value.map { $0.itemCount > 0 || $0.isCount } == true ? .results : .console
        } catch let failure as ScriptError {
            flushConsole()
            scriptOutcome = .failed
            append(.error, failure.description)
            error = QueryStatementError(message: failure.description, offset: failure.offset(in: text) ?? 0)
            result = .idle
            outputTab = .console
        } catch is CancellationError {
            flushConsole()
            // `cancel()` already said so when the user cancelled; otherwise a new run replaced this one.
            let replaced = scriptOutcome != .cancelled
            if replaced {
                scriptOutcome = .cancelled
                append(.warning, String(localized: "queryBuilder.scriptCancelled", defaultValue: "Cancelled."))
            }
            if let warning = interruption.warning {
                cancelledDuringWrite = true
                // The new run's console replaces this one before anyone reads it: it starts with the warning.
                if replaced { carriedWarning = warning }
            }
            result = .idle
        } catch {
            flushConsole()
            result = .failed(Problem.unexpected(error))
            outputTab = .console
        }
    }

    /// Puts a script's outcome in the Results tab: its last query (run and paged like a single statement) or value.
    private func show(_ outcome: ScriptResult, client: any DatabaseClient) async throws {
        switch outcome {
        case .none:
            lastStatement = nil
            result = .idle
        case .value(let value):
            lastStatement = nil
            result = .loaded(Self.queryResult(for: value))
        case .query(let statement, let namespace):
            let value = try await runner.run(statement, in: namespace, client: client)
            lastStatement = statement
            resultNamespace = namespace
            resultConnectionID = runConnectionID
            result = .loaded(value)
        }
    }

    public static func queryResultForTesting(_ value: BSONValue) -> QueryResult { queryResult(for: value) }

    /// The most items a script's returned array shows in Results; the status says "first N" beyond that.
    static let scriptValueLimit = 1_000

    /// A script's value as results: documents as rows, a whole number as a count, anything else as values.
    static func queryResult(for value: BSONValue) -> QueryResult {
        switch value {
        case .document(let document):
            return .documents([document], hasMore: false)
        case .array(let array):
            let all = array.map(\.value)
            let values = Array(all.prefix(scriptValueLimit))
            let more = all.count > values.count
            let documents = values.compactMap { value -> BSONDocument? in
                if case .document(let document) = value { return document }
                return nil
            }
            return documents.count == values.count && !values.isEmpty
                ? .documents(documents, hasMore: more) : .values(values, hasMore: more)
        case .int32(let number):
            return .count(Int64(number))
        case .int64(let number):
            return .count(number)
        default:
            return .values([value], hasMore: false)
        }
    }

    private func resolveScript(on target: Target) async -> (
        client: any DatabaseClient, database: String, profile: ConnectionProfile
    )? {
        guard let id = target.connectionID, let node = workspace.node(id) else {
            error = QueryStatementError(
                message: String(
                    localized: "queryBuilder.chooseAConnectionTo",
                    defaultValue: "Choose a connection to run the query on."), offset: 0)
            return nil
        }
        guard let database = target.database else {
            error = QueryStatementError(
                message: String(
                    localized: "queryBuilder.chooseADatabaseTo", defaultValue: "Choose a database to run the query on."),
                offset: 0)
            return nil
        }
        guard let client = await connectedClient(id) else { return nil }
        return (client, database, node.profile)
    }

    private func append(_ kind: ConsoleEntry.Kind, _ text: String) {
        consoleBuffer.add(kind, text)
        flushConsole()
    }

    private func flushConsole() {
        console = consoleBuffer.entries
    }

    /// Whether a run left anything to show; until then the output pane shows only an invitation to write a query.
    public var hasOutput: Bool { !console.isEmpty || result != .idle || scriptOutcome != nil }

    /// The whole console as plain text, one line per entry (warnings and errors keep their prefix), for Copy.
    public var consoleText: String {
        console.map { entry in
            switch entry.kind {
            case .warning: String(localized: "consoleView.warning", defaultValue: "Warning: ") + entry.text
            case .error: String(localized: "consoleView.error", defaultValue: "Error: ") + entry.text
            case .output, .info, .call: entry.text
            }
        }.joined(separator: "\n")
    }

    /// Hands the output pane a snapshot of the console.
    public func clearConsole() {
        consoleBuffer.reset()
        console = []
    }

    /// What the result views show: documents as they are, distinct values as `{ value: … }` rows, a count as one row.
    public var resultDocuments: [BSONDocument] {
        switch result.value {
        case .documents(let documents, _)?: documents
        case .values(let values, _)?: values.map { ["value": $0] }
        case .count(let count)?: [["count": .int64(count)]]
        case nil: []
        }
    }

    /// Whether Show More can read another page (a script's capped value can't).
    public var hasMore: Bool {
        guard lastStatement != nil else { return false }
        return switch result.value {
        case .documents(_, let more)?, .values(_, let more)?: more
        default: false
        }
    }

    /// "12 documents · 18 ms", "first 50 documents · …", "3 values", "count: 1,204".
    public var status: String {
        switch result {
        case .idle:
            switch scriptOutcome {
            case .finished(let time)?:
                return String(
                    localized: "queryBuilder.scriptFinishedStatus",
                    defaultValue: "Script finished · \(Self.format(time))")
            case .failed?:
                return String(
                    localized: "queryBuilder.scriptFailedStatus", defaultValue: "Script stopped with an error")
            case .cancelled? where cancelledDuringWrite:
                return String(
                    localized: "queryBuilder.scriptCancelledDuringWriteStatus",
                    defaultValue: "Script cancelled during a write, which may have been applied")
            case .cancelled?:
                return String(localized: "queryBuilder.scriptCancelledStatus", defaultValue: "Script cancelled")
            case nil:
                // Nothing has run: the status bar stays empty.
                return ""
            }
        case .loading: return String(localized: "queryBuilder.running", defaultValue: "Running…")
        case .failed: return String(localized: "queryBuilder.failed", defaultValue: "Failed")
        case .loaded(let value):
            let time = duration.map { " · " + Self.format($0) } ?? ""
            switch value {
            case .documents(let documents, let more):
                return
                    (more
                    ? String(
                        localized: "queryBuilder.firstDocuments", defaultValue: "first \(documents.count) documents")
                    : Self.inflected(
                        AttributedString(
                            localized: "queryBuilder.documentCount",
                            defaultValue: "^[\(documents.count) document](inflect: true)"))) + time
            case .values(let values, let more):
                return
                    (more
                    ? String(localized: "queryBuilder.firstValues", defaultValue: "first \(values.count) values")
                    : Self.inflected(
                        AttributedString(
                            localized: "queryBuilder.valueCount",
                            defaultValue: "^[\(values.count) value](inflect: true)")))
                    + time
            case .count(let count):
                return String(localized: "queryBuilder.count", defaultValue: "count: \(count.formatted())") + time
            }
        }
    }

    /// "1 document" / "2 documents" through automatic grammar agreement.
    static func inflected(_ text: AttributedString) -> String { String(text.characters) }

    static func format(_ duration: Duration) -> String { ElapsedTime.format(duration) }

    /// Reads the next page after the shown results, from the connection and namespace they came from (the pickers
    /// may point elsewhere by now). A page that arrives after a newer run, or anything else that replaced the
    /// results, is dropped.
    public func loadMore() async {
        guard !isLoadingMore, let statement = lastStatement, let namespace = resultNamespace,
            let connection = resultConnectionID, case .loaded(let shown) = result,
            let client = workspace.client(for: connection)
        else { return }
        let shownRevision = revision
        pageRevision = shownRevision
        defer { if pageRevision == shownRevision { pageRevision = nil } }
        do {
            let next = try await runner.run(statement, in: namespace, client: client, offset: shown.itemCount)
            guard revision == shownRevision else { return }
            switch (shown, next) {
            case (.documents(let old, _), .documents(let new, let more)):
                result = .loaded(.documents(old + new, hasMore: more))
            case (.values(let old, _), .values(let new, let more)):
                result = .loaded(.values(old + new, hasMore: more))
            default:
                break
            }
        } catch {
            guard revision == shownRevision else { return }
            problem = Problem.unexpected(error)
        }
    }

    private var runner: QueryRunner {
        let defaults = workspace.queryDefaults()
        return QueryRunner(pageSize: defaults.pageSize, maxTimeMS: defaults.maxTimeMS)
    }

    /// The namespace and client for `statement` on `target`, connecting as `initiator`. A refusal is also shown in the
    /// editor, a failure in the results.
    private func resolve(_ statement: QueryStatement, on target: Target, initiator: ConnectInitiator) async -> Result<
        (namespace: MongoNamespace, client: any DatabaseClient), AgentRunFailure
    > {
        func refuse(_ message: String) -> Result<
            (namespace: MongoNamespace, client: any DatabaseClient), AgentRunFailure
        > {
            error = QueryStatementError(message: message, offset: 0)
            return .failure(.refused(message))
        }
        guard let id = target.connectionID, workspace.node(id) != nil else {
            return refuse(
                String(
                    localized: "queryBuilder.chooseAConnectionTo",
                    defaultValue: "Choose a connection to run the query on."))
        }
        guard let database = target.database else {
            return refuse(
                String(
                    localized: "queryBuilder.chooseADatabaseTo", defaultValue: "Choose a database to run the query on.")
            )
        }
        guard let collection = statement.collection ?? target.collection else {
            return refuse(
                String(
                    localized: "queryBuilder.chooseACollectionOr",
                    defaultValue: "Choose a collection, or name one in the query: db.<collection>.find(…)."))
        }
        guard let client = await connectedClient(id, initiator: initiator) else {
            if Task.isCancelled { return .failure(.cancelled) }
            // The SSH tunnel's problems name its server, user and files: agents get a sentence instead (MCP-36).
            if let agentText = workspace.node(id)?.agentFailureText { return .failure(.connectionFailed(agentText)) }
            guard case .failed(let problem) = result else { return .failure(.cancelled) }
            return .failure(.failed(problem))
        }
        return .success((MongoNamespace(database: database, collection: collection), client))
    }

    /// Connects `id` as `initiator`; on failure shows why in the results and returns nil.
    private func connectedClient(_ id: UUID, initiator: ConnectInitiator = .user) async -> (any DatabaseClient)? {
        await workspace.connect(id, initiator: initiator)
        if let client = workspace.client(for: id) { return client }
        let failure: Problem? = if case .failed(let problem)? = workspace.node(id)?.state { problem } else { nil }
        result = .failed(
            failure
                ?? Problem(
                    title: String(localized: "common.notConnected", defaultValue: "Not connected"),
                    message: String(
                        localized: "queryBuilder.connectAndTryAgain", defaultValue: "Connect and try again.")
                ))
        return nil
    }

    // MARK: Saved queries

    /// Saved queries for the current target (global ones always), matching `search`, by folder then name. With
    /// "Named in Query", the collection the text names counts (QA F-M11-3).
    public var visibleSavedQueries: [SavedQuery] {
        let collection = target.collection ?? QueryStatementParser.namedCollection(in: text)
        let namespace = target.database.flatMap { database in
            collection.map { MongoNamespace(database: database, collection: $0) }
        }
        return savedQueries.filter { $0.applies(to: target.connectionID, namespace: namespace) && $0.matches(search) }
    }

    /// Every folder name in use, for the Save sheet.
    public var folders: [String] {
        Array(Set(savedQueries.compactMap(\.folder))).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    public func reloadSavedQueries() async {
        do {
            savedQueries = try await store.all()
        } catch {
            problem = Problem.unexpected(error)
        }
    }

    /// Whether the text differs from the opened saved query.
    public var hasUnsavedChanges: Bool { current.map { $0.text != text } ?? !text.isEmpty }

    /// Saves the text as a new query. A collection query needs a chosen collection (or one named in the text).
    @discardableResult
    public func save(name: String, folder: String?, global: Bool) async -> SavedQuery? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            problem = Problem(
                title: String(localized: "queryBuilder.nameTheQuery", defaultValue: "Name the query"),
                message: String(localized: "queryBuilder.aSavedQueryNeeds", defaultValue: "A saved query needs a name.")
            )
            return nil
        }
        let scope: SavedQuery.Scope
        if global {
            scope = .global
        } else {
            let named = QueryStatementParser.namedCollection(in: text)
            guard let id = target.connectionID, let database = target.database,
                let collection = named ?? target.collection
            else {
                problem = Problem(
                    title: String(
                        localized: "queryBuilder.chooseACollectionFirst", defaultValue: "Choose a collection first"),
                    message: String(
                        localized:
                            "queryBuilder.aCollectionQueryIs",
                        defaultValue:
                            "A collection query is saved for one connection and collection. Choose them, or save it as global."
                    ))
                return nil
            }
            scope = .collection(connectionID: id, namespace: MongoNamespace(database: database, collection: collection))
        }
        let folder = folder?.trimmingCharacters(in: .whitespacesAndNewlines)
        let query = SavedQuery(
            name: trimmed, folder: folder?.isEmpty == false ? folder : nil, scope: scope, text: text, createdAt: now())
        guard await persist(query) else { return nil }
        current = query
        return query
    }

    /// Saves the text into the opened query. Not when the text now queries another collection than the one it's saved
    /// for (QA F-M11-1: "Refunded orders" quietly became a users count, still listed under orders).
    @discardableResult
    public func saveChanges() async -> Bool {
        guard var query = current else { return false }
        if case .collection(_, let namespace) = query.scope,
            let named = QueryStatementParser.namedCollection(in: text),
            !named.utf8.elementsEqual(namespace.collection.utf8)
        {
            let name = query.name
            let saved = namespace.collection
            problem = Problem(
                title: String(
                    localized: "queryBuilder.otherCollectionTitle", defaultValue: "“\(name)” is saved for \(saved)"),
                message: String(
                    localized: "queryBuilder.otherCollectionMessage",
                    defaultValue:
                        "The text now queries \(named). Save it as a new query, or change the collection back."))
            return false
        }
        query.text = text
        query.updatedAt = now()
        guard await persist(query) else { return false }
        current = query
        return true
    }

    public func rename(_ id: UUID, to name: String, folder: String?) async {
        guard var query = savedQueries.first(where: { $0.id == id }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        query.name = trimmed
        query.folder = folder?.isEmpty == false ? folder : nil
        query.updatedAt = now()
        if await persist(query), current?.id == id { current = query }
    }

    /// The saved query whose name and folder are being changed (Rename…), and the one waiting for Delete's
    /// confirmation (QA F-M11-2: no rename, and Delete took it at once). Shown by the builder, not the list's popover.
    public var renaming: SavedQuery?
    public var deleting: SavedQuery?

    /// Deletes the query the dialog asked about. It's passed in, not read from `deleting`: dismissing the dialog clears
    /// that before the deletion runs (QA review R1).
    public func confirmDelete(_ query: SavedQuery) async {
        deleting = nil
        await delete(query.id)
    }

    public func delete(_ id: UUID) async {
        do {
            try await store.delete(id)
            savedQueries.removeAll { $0.id == id }
            if current?.id == id { current = nil }
        } catch {
            problem = Problem.unexpected(error)
        }
    }

    /// Puts a saved query in the editor; a collection query also chooses its connection and collection.
    public func open(_ query: SavedQuery) {
        if case .collection(let id, let namespace) = query.scope {
            target = Target(connectionID: id, database: namespace.database, collection: namespace.collection)
        }
        text = query.text
        current = query
        result = .idle
        error = nil
        pendingOpen = nil
    }

    /// A saved query the user picked while the editor held unsaved text; the view asks before `open` replaces it.
    public private(set) var pendingOpen: SavedQuery?

    /// Opens `query` from the saved-queries list, or, when that would replace text that isn't saved anywhere, sets
    /// `pendingOpen` so the view can ask first (H7).
    public func requestOpen(_ query: SavedQuery) {
        if hasUnsavedChanges, text != query.text {
            pendingOpen = query
        } else {
            open(query)
        }
    }

    /// The user kept the editor's text.
    public func cancelPendingOpen() { pendingOpen = nil }

    /// Starts a new, unsaved query (keeps the target).
    public func newQuery() {
        text = ""
        current = nil
        result = .idle
        error = nil
    }

    public func dismissProblem() { problem = nil }

    private func persist(_ query: SavedQuery) async -> Bool {
        do {
            try await store.save(query)
            savedQueries.removeAll { $0.id == query.id }
            savedQueries.append(query)
            savedQueries = savedQueries.sortedForDisplay()
            problem = nil
            return true
        } catch {
            problem = Problem(
                title: String(localized: "queryBuilder.couldntSaveTheQuery", defaultValue: "Couldn't save the query"),
                message: String(localized: "queryBuilder.tryAgain", defaultValue: "Try again."),
                details: String(describing: error))
            return false
        }
    }
}

/// The writes a script run has already asked about: the first write of each kind to each collection asks, even where
/// the policy wouldn't ask at all, so one approved insert never lets the replacements or index builds that follow run
/// unasked (QRY-10).
final class AskedWrites {
    /// One kind of write to one collection. Names by their UTF-8 bytes, as the server tells collections apart: Swift's
    /// `String` equality would make "café" composed and "café" decomposed one collection, and the second would never
    /// be asked about.
    struct Key: Hashable {
        enum Kind: Hashable {
            case insert, update, replace, delete, createIndex, dropIndex, aggregateWrite
        }

        var database: [UInt8]
        var collection: [UInt8]
        var kind: Kind

        init(_ namespace: MongoNamespace, _ kind: Kind) {
            database = Array(namespace.database.utf8)
            collection = Array(namespace.collection.utf8)
            self.kind = kind
        }
    }

    private(set) var asked: Set<Key> = []

    /// Whether `operation` asks whatever the policy says: the first write of its kind to a collection, a write whose
    /// kind or target can't be told, and every TTL index (the server then deletes documents on its own).
    func mustAsk(_ operation: DatabaseOperation) -> Bool {
        if Self.createsExpiringIndex(operation) { return true }
        guard let keys = Self.keys(for: operation) else { return true }
        return !keys.isSubset(of: asked)
    }

    /// Notes an approved write: the next one of its kind to the same collection asks only if the policy says so.
    func approved(_ operation: DatabaseOperation) {
        if let keys = Self.keys(for: operation) { asked.formUnion(keys) }
    }

    /// What `operation` writes, kind by collection: a `$out`/`$merge` pipeline's targets (not the collection it
    /// reads), or the operation's own collection. Nil when that can't be told, so the write always asks.
    static func keys(for operation: DatabaseOperation) -> Set<Key>? {
        switch operation {
        case .insert(let namespace, _): return [Key(namespace, .insert)]
        case .update(let namespace, _, _, _, _): return [Key(namespace, .update)]
        case .replace(let namespace, _, _, _): return [Key(namespace, .replace)]
        case .delete(let namespace, _, _): return [Key(namespace, .delete)]
        case .createIndex(let namespace, _, _): return [Key(namespace, .createIndex)]
        case .dropIndex(let namespace, _): return [Key(namespace, .dropIndex)]
        case .aggregate(let namespace, let pipeline, _):
            let targets = SafetyValidator.writeStages(in: pipeline, database: namespace.database).map(\.namespace)
            guard !targets.isEmpty, targets.allSatisfy({ $0 != nil }) else { return nil }
            return Set(targets.compactMap { $0.map { Key($0, .aggregateWrite) } })
        case .find, .count, .distinct, .setIndexHidden, .dropCollection, .dropDatabase, .renameCollection:
            return nil
        }
    }

    /// A TTL index: its options set `expireAfterSeconds` (read by bytes, and as `SafetyValidator` reads it).
    static func createsExpiringIndex(_ operation: DatabaseOperation) -> Bool {
        guard case .createIndex(_, _, let options?) = operation else { return false }
        return options.contains { $0.key.utf8.elementsEqual("expireAfterSeconds".utf8) }
            || SafetyValidator.validate(operation, actor: .user).contains { $0.code == .expiringIndex }
    }
}

/// Whether a cancel interrupted a script's write, as the engine reports it from the cancelling thread.
nonisolated final class InterruptedWrite: Sendable {
    private let state = Mutex<String?>(nil)

    /// The engine's console warning about the interrupted write; nil when none was in flight.
    var warning: String? { state.withLock { $0 } }

    func note(_ warning: String) { state.withLock { $0 = warning } }
}
