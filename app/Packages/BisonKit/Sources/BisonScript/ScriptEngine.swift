import BSONCore
import BisonDomain
import Foundation
import JavaScriptCore
import SuiteCore
import Synchronization

/// Runs Query Builder scripts: any JavaScript, with a mongosh-style `db` (QRY-10). Each run gets a fresh
/// JavaScriptCore context on its own thread, so a long script never blocks the main thread or Swift's pool; database
/// calls block that thread while the async client works. Writes wait for the app's confirmation.
public enum ScriptEngine {
    /// Runs `script` and returns what the Results tab should show. Throws `ScriptError` when the script fails and
    /// `CancellationError` when the calling task is cancelled. Cancelling stops the script at its next database
    /// call or print; a pure-JavaScript loop can't be interrupted (JavaScriptCore has no public API for it), so its
    /// run returns at once and the loop is left to finish on its own low-priority thread (see `abandonedRuns`).
    public static func run(_ script: String, environment: ScriptEnvironment) async throws -> ScriptResult {
        let session = ScriptSession(environment: environment)
        let outcome = Mutex<CheckedContinuation<Result<ScriptResult, ScriptError>, Never>?>(nil)
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation {
                (continuation: CheckedContinuation<Result<ScriptResult, ScriptError>, Never>) in
                outcome.withLock { $0 = continuation }
                let thread = Thread {
                    let result = session.execute(script)
                    session.threadFinished()
                    outcome.withLock { $0.take() }?.resume(returning: result)
                }
                thread.name = "app.tallhorn.script"
                // Low priority: a loop the user cancelled but JavaScriptCore can't stop mustn't starve the app.
                thread.qualityOfService = .utility
                thread.stackSize = 16 << 20  // deep recursion in user scripts shouldn't crash the app
                thread.start()
            }
        } onCancel: {
            session.cancel()
            // A pure-JavaScript loop never reaches a database call, so don't wait for the thread to notice.
            if let continuation = outcome.withLock({ $0.take() }) {
                // A write already sent may still be applied: say so while the console is still this run's.
                session.reportInterruptedWrite()
                session.abandon()
                continuation.resume(returning: .failure(ScriptSession.cancelled))
            }
        }
        switch result {
        case .success(let value): return value
        case .failure(let error) where error == ScriptSession.cancelled: throw CancellationError()
        case .failure(let error): throw error
        }
    }

    /// Cancelled runs whose thread is still executing JavaScript (a loop that never calls into Bison).
    public static var abandonedRuns: Int { ScriptSession.abandoned.withLock { $0 } }
}

/// One script run. Everything except the Mutex-guarded state is touched only on the script's thread.
// `@unchecked Sendable`: the JavaScriptCore context, cursors and counters live on the one thread that runs the
// script; the only cross-thread state (cancel flag, in-flight task, lifecycle) is behind Mutexes.
final class ScriptSession: @unchecked Sendable {
    static let cancelled = ScriptError(
        message: String(localized: "scriptEngine.cancelled", defaultValue: "The script was cancelled."))
    /// How many abandoned runs are still executing (see `ScriptEngine.abandonedRuns`).
    static let abandoned = Mutex(0)

    let environment: ScriptEnvironment
    private let isCancelled = Mutex(false)
    private let current = Mutex<Task<Void, Never>?>(nil)
    /// (the run returned early, the thread is still going)
    private let lifecycle = Mutex((abandoned: false, threadDone: false))
    /// Where a write sent to the server is going, until its reply arrives: a cancel then can't promise nothing changed.
    private let writeInFlight = Mutex<MongoNamespace?>(nil)
    private let cursorSession: any CursorSession
    private var cursors: [Int: ScriptCursor] = [:]
    private var nextCursorID = 1
    /// A write the user declined or the policy refused. It ends the run: every later call into Bison throws it again,
    /// and the run fails with it even when the script catches it (`for … { try { insertOne(d) } catch {} }` must not
    /// go on writing after Cancel).
    private var refusal: ScriptError?

    init(environment: ScriptEnvironment) {
        self.environment = environment
        cursorSession = environment.client.cursorSession()
    }

    func cancel() {
        isCancelled.withLock { $0 = true }
        current.withLock { $0 }?.cancel()
        // Release the connection and server cursors now, even if the thread is stuck in JavaScript.
        let session = cursorSession
        Task { await session.finish() }
    }

    /// The run returned while the thread keeps going.
    func abandon() {
        let counts = lifecycle.withLock { state -> Bool in
            guard !state.threadDone else { return false }
            state.abandoned = true
            return true
        }
        if counts { Self.abandoned.withLock { $0 += 1 } }
    }

    func threadFinished() {
        let wasAbandoned = lifecycle.withLock { state -> Bool in
            state.threadDone = true
            return state.abandoned
        }
        if wasAbandoned { Self.abandoned.withLock { $0 -= 1 } }
    }

    /// The run is being cancelled: when a write was on its way to the server, it may still be applied, so the console
    /// mustn't suggest nothing changed.
    func reportInterruptedWrite() {
        guard let namespace = writeInFlight.withLock({ $0 }) else { return }
        let warning = String(
            localized: "scriptEngine.writeInterrupted",
            defaultValue:
                "The script was cancelled while a write to \(namespace.description) was in progress, so that write may still have been applied. Check the collection before running the script again."
        )
        log(.warning, warning)
        environment.writeInterrupted(warning)
    }

    /// Passes a console line on, unless the run has already returned while its thread goes on (a cancelled run): the
    /// line would land in the next run's console. Under the lifecycle lock, so none is still on its way once the run
    /// has returned.
    func log(_ kind: ConsoleEntry.Kind, _ text: String) {
        lifecycle.withLock { state in
            guard !state.abandoned else { return }
            environment.log(kind, text)
        }
    }

    /// Runs a write: while it's in flight, a cancel says the write may have been applied.
    private func writing<T>(to namespace: MongoNamespace, _ body: () throws -> T) throws -> T {
        writeInFlight.withLock { $0 = namespace }
        defer { writeInFlight.withLock { $0 = nil } }
        return try body()
    }

    // MARK: Running

    func execute(_ script: String) -> Result<ScriptResult, ScriptError> {
        defer { finishCursors() }
        guard let context = JSContext() else {
            return .failure(ScriptError(message: "JavaScriptCore is unavailable"))
        }
        let host: @convention(block) (String, String) -> String = { [unowned self] operation, payload in
            do {
                return try self.handle(operation, payload)
            } catch {
                let message = (error as? ScriptError)?.message ?? String(describing: error)
                let current = JSContext.current()
                let exception = JSValue(newErrorFromMessage: Self.truncated(message), in: current)
                current?.exception = exception
                if let exception { self.locateRefusal(exception) }
                return "null"
            }
        }
        context.setObject(host, forKeyedSubscript: "__bisonHost" as NSString)
        context.evaluateScript(ScriptPrelude.source, withSourceURL: URL(string: "tallhorn-prelude.js"))
        if let exception = context.exception {
            if isCancelled.withLock({ $0 }) { return .failure(Self.cancelled) }
            return .failure(ScriptError(message: "The script runtime didn't start: \(exception)"))
        }
        let completion = context.evaluateScript(script, withSourceURL: URL(string: "script.js"))
        var failure = context.exception.map(Self.error(from:))
        if failure == nil {
            // An async script's promise settles while JavaScriptCore runs the pending promise jobs, which it does
            // when the call that attaches to the promise returns.
            let settle = context.objectForKeyedSubscript("__bisonSettle")
            _ = settle?.call(withArguments: [completion ?? JSValue(undefinedIn: context) as Any])
            if let rejection = context.objectForKeyedSubscript("__bisonRejection")?.call(withArguments: []),
                rejection.isObject, let reason = rejection.objectForKeyedSubscript("reason")
            {
                failure = Self.error(from: reason)
            }
        }
        if isCancelled.withLock({ $0 }), failure != nil || refusal != nil { return .failure(Self.cancelled) }
        if let refusal { return .failure(refusal) }
        if let failure { return .failure(failure) }
        let text = context.objectForKeyedSubscript("__bisonResult")?.call(withArguments: [])?.toString() ?? "{}"
        // Rendering the final value runs the script's own getters, and one may write: a write declined there still
        // ends the run, although the rendering swallowed the error.
        if let refusal { return .failure(isCancelled.withLock({ $0 }) ? Self.cancelled : refusal) }
        do {
            return .success(try result(from: text))
        } catch {
            if isCancelled.withLock({ $0 }) { return .failure(Self.cancelled) }
            return .failure(error as? ScriptError ?? ScriptError(message: String(describing: error)))
        }
    }

    /// The first refusal reaches the script as `exception`: keep the script line it points at for the run's error.
    private func locateRefusal(_ exception: JSValue) {
        guard let refusal, refusal.line == nil else { return }
        let located = Self.error(from: exception)
        self.refusal = ScriptError(message: refusal.message, line: located.line, column: located.column)
    }

    /// Cursors the script left open still hold server cursors; release them and the connection when the run ends.
    private func finishCursors() {
        cursors = [:]
        let session = cursorSession
        blockOn { await session.finish() }
    }

    static func error(from exception: JSValue) -> ScriptError {
        var message = exception.toString() ?? "Error"
        // Bison's own refusals read better without JavaScript's generic prefix.
        if message.hasPrefix("Error: ") { message.removeFirst("Error: ".count) }
        // Errors raised inside Bison's API point at the prelude; the stack's first frame in the script is the
        // user's line.
        if let stack = exception.objectForKeyedSubscript("stack")?.toString(),
            let frame = stack.firstMatch(of: /script\.js:(\d+):(\d+)/)
        {
            return ScriptError(message: message, line: Int(frame.output.1), column: Int(frame.output.2))
        }
        func number(_ key: String) -> Int? {
            guard let value = exception.objectForKeyedSubscript(key), value.isNumber else { return nil }
            return Int(value.toInt32())
        }
        return ScriptError(message: message, line: number("line"), column: number("column"))
    }

    /// What the Results tab shows for the script's final value (as `__bisonResult` renders it).
    private func result(from text: String) throws -> ScriptResult {
        guard let document = try? ShellParser().parseDocument(text) else { return .none }
        if case .document(let cursor)? = document["cursor"], let query = ScriptCursorSpec(cursor) {
            // A cursor the script never opened still mustn't lose an option, or point somewhere else, on its way to
            // Results.
            try Self.checkOptions(cursor["spec"]?.asDocument ?? [:], of: query.kind)
            try Self.check(query.namespace)
            // A pipeline that writes runs only when the script opens it, after confirmation. The prelude never
            // returns one, but the script can change what the prelude's own code sees (a Proxy hides a stage from
            // `in`), so the engine checks for itself: never run from here or handed to Results.
            guard !query.writesData else { throw Self.writePipelineResult }
            // Results can't carry an aggregation's collation (which changes what matches), allowDiskUse or the
            // cursor's own time limit: read the first results here instead, with them (one more than Results lists,
            // so it can say there are more).
            if query.needsScriptRead {
                let documents = try read(ScriptCursor(spec: query), limit: Self.resultsReadLimit)
                return .value(.array(BSONDocument(array: documents.map { .document($0) })))
            }
            return .query(query.statement, query.namespace)
        }
        if let value = document["value"] { return .value(value) }
        return .none
    }

    /// One more than the Results tab lists for a script's value (`QueryBuilderModel.scriptValueLimit`).
    static let resultsReadLimit = 1_001

    // MARK: Host calls from JavaScript

    func handle(_ operation: String, _ payload: String) throws -> String {
        try checkCancelled()
        if let refusal { throw refusal }
        switch operation {
        case "newObjectId": return ObjectId.generate().hex
        case "newUUID": return Foundation.UUID().uuidString.lowercased()
        case "database": return environment.database
        case "format": return try format(payload)
        case "unsupportedCursor":
            let name = (try? Self.document(payload))?["name"]?.asString ?? ""
            return String(
                localized: "scriptEngine.unsupportedCursor",
                defaultValue: "\(name)() isn't supported in Tallhorn scripts yet.")
        default: break
        }
        let arguments = try Self.document(payload)
        switch operation {
        case "log":
            let kind = arguments["text"].flatMap { _ in arguments["kind"]?.asString }.flatMap(ConsoleEntry.Kind.init)
            log(kind ?? .output, arguments["text"]?.asString ?? "")
            return "null"
        case "sleep":
            try sleep(milliseconds: arguments["ms"].flatMap(Self.integer) ?? 0)
            return "null"
        case "isoDate":
            return ScriptSyntax.render(.document(["date": try Self.isoDate(arguments["text"]?.asString ?? "")]))
        case "unsupported":
            throw Self.unsupported(arguments["what"]?.asString ?? "")
        case "closeCursor":
            if let id = arguments["id"].flatMap(Self.integer) { closeCursor(Int(id)) }
            return "null"
        default:
            return ScriptSyntax.render(.document(try database(operation, arguments)))
        }
    }

    private func database(_ operation: String, _ arguments: BSONDocument) throws -> BSONDocument {
        switch operation {
        case "openCursor": return try openCursor(arguments)
        case "nextBatch": return try nextBatch(arguments)
        case "count": return try count(arguments)
        case "estimatedCount":
            let namespace = try Self.namespace(arguments)
            // The estimate takes no options here: refuse them rather than ignore them.
            if let option = arguments["options"]?.asDocument?.keys.first { throw Self.unsupportedOption(option) }
            let count = try wait { [environment] in
                try await environment.client.estimatedCount(of: namespace, maxTimeMS: environment.maxTimeMS)
            }
            return ["count": Self.number(count)]
        case "distinct": return try distinct(arguments)
        case "insert": return try insert(arguments)
        case "update": return try update(arguments)
        case "replace": return try replace(arguments)
        case "delete": return try delete(arguments)
        case "createIndex": return try createIndex(arguments)
        case "dropIndex": return try dropIndex(arguments)
        case "listIndexes":
            let namespace = try Self.namespace(arguments)
            let indexes = try wait { [environment] in
                try await environment.client.listIndexes(in: namespace, maxTimeMS: environment.maxTimeMS)
            }
            return ["indexes": .array(BSONDocument(array: indexes.map { .document(Self.indexDocument($0)) }))]
        case "listCollections":
            let database = try Self.checkedDatabase(arguments["database"]?.asString ?? environment.database)
            let collections = try wait { [environment] in
                try await environment.client.listCollections(in: database, maxTimeMS: environment.maxTimeMS)
            }
            return ["names": .array(BSONDocument(array: collections.map { .string($0.name) }))]
        case "collectionStats":
            let namespace = try Self.namespace(arguments)
            let stats = try wait { [environment] in
                try await environment.client.collectionStats(of: namespace, maxTimeMS: environment.maxTimeMS)
            }
            return ["stats": .document(Self.document(stats))]
        case "databaseStats":
            let database = try Self.checkedDatabase(arguments["database"]?.asString ?? environment.database)
            let stats = try wait { [environment] in
                try await environment.client.databaseStats(database, maxTimeMS: environment.maxTimeMS)
            }
            return ["stats": .document(Self.document(stats))]
        case "explain": return try explain(arguments)
        default:
            throw ScriptError(message: "Unknown operation \(operation)")
        }
    }

    // MARK: Reads

    private func openCursor(_ arguments: BSONDocument) throws -> BSONDocument {
        guard case .document(let body)? = arguments["spec"], let namespaceDocument = arguments["namespace"],
            let spec = ScriptCursorSpec(
                ["namespace": namespaceDocument, "kind": arguments["kind"] ?? "find", "spec": .document(body)])
        else { throw ScriptError(message: "Invalid cursor") }
        try Self.checkOptions(body, of: spec.kind)
        try Self.check(spec.namespace)
        let cursor = ScriptCursor(spec: spec)
        log(.call, spec.shellText)
        let id = nextCursorID
        nextCursorID += 1
        if spec.writesData {
            // The collections it writes must be the ones the confirmation names, too.
            let targets = SafetyValidator.writeStages(in: spec.pipeline, database: spec.namespace.database)
                .compactMap(\.namespace)
            for target in targets { try Self.check(target) }
            try confirm(
                .aggregate(spec.namespace, pipeline: spec.pipeline, writeStagesAllowed: true), affectedCount: nil)
            // Through the run's cursor session, which passes the pipeline's collation, allowDiskUse and time limit.
            _ = try writing(to: targets.first ?? spec.namespace) { try read(cursor) }
            log(.info, String(localized: "scriptEngine.pipelineRan", defaultValue: "The pipeline ran."))
            return ["id": .int32(Int32(clamping: id)), "exhausted": true]
        }
        cursors[id] = cursor
        return ["id": .int32(Int32(clamping: id))]
    }

    private func nextBatch(_ arguments: BSONDocument) throws -> BSONDocument {
        guard let id = arguments["id"].flatMap(Self.integer), let cursor = cursors[Int(id)] else {
            throw ScriptError(message: "The cursor is closed")
        }
        let documents = try fetch(cursor)
        let exhausted = cursor.isExhausted || documents.isEmpty
        if exhausted {
            // findOne's single read isn't worth a console line of its own.
            if arguments["quiet"] != .bool(true) { log(.call, Self.readSummary(cursor.fetched)) }
            // Release the server cursor with its last batch, not when the run ends: a loop of findOne calls, or cursors
            // the script stops reading after their last batch, would otherwise keep one open each.
            closeCursor(Int(id))
        }
        return [
            "documents": .array(BSONDocument(array: documents.map { .document($0) })), "exhausted": .bool(exhausted),
        ]
    }

    /// Forgets a script cursor and closes its server cursor, if it has one.
    private func closeCursor(_ id: Int) {
        guard let cursor = cursors.removeValue(forKey: id) else { return }
        close(cursor)
    }

    private func close(_ cursor: ScriptCursor) {
        guard let sessionID = cursor.sessionID else { return }
        cursor.sessionID = nil
        let session = cursorSession
        blockOn { await session.close(sessionID) }
    }

    /// The cursor's next batch (of at most `max` documents) from its server cursor, opened on first use.
    private func fetch(_ cursor: ScriptCursor, max: Int = .max) throws -> [BSONDocument] {
        let session = cursorSession
        let maxTimeMS = cursor.spec.maxTimeMS ?? environment.maxTimeMS
        if cursor.sessionID == nil {
            let request = cursor.request
            let namespace = cursor.spec.namespace
            cursor.sessionID = try wait { try await session.open(request, in: namespace, maxTimeMS: maxTimeMS) }
        }
        guard let sessionID = cursor.sessionID else { return [] }
        // Bounded by bytes as well as by count: a thousand 2 MB documents mustn't reach the script in one batch.
        let (batchSize, batchBytes) = (Swift.max(1, min(environment.batchSize, max)), environment.batchBytes)
        let batch = try wait { try await session.next(sessionID, max: batchSize, maxBytes: batchBytes) }
        cursor.fetched += batch.documents.count
        if batch.isExhausted { cursor.isExhausted = true }
        return batch.documents
    }

    /// Reads a cursor to its end (or `limit` documents) on the run's session, then closes its server cursor.
    private func read(_ cursor: ScriptCursor, limit: Int = .max) throws -> [BSONDocument] {
        defer { close(cursor) }
        var documents: [BSONDocument] = []
        while documents.count < limit, !cursor.isExhausted {
            // No more than the limit leaves room for: the last batch isn't read only to be dropped.
            let batch = try fetch(cursor, max: limit - documents.count)
            if batch.isEmpty { break }
            documents += batch
        }
        return Array(documents.prefix(limit))
    }

    private func count(_ arguments: BSONDocument) throws -> BSONDocument {
        let namespace = try Self.namespace(arguments)
        let filter = arguments["filter"]?.asDocument ?? [:]
        let options = try Self.readOptions(arguments)
        log(.call, "\(namespace).countDocuments(\(ShellSyntax.render(.document(filter))))")
        let count = try wait { [environment] in
            try await environment.client.count(
                filter, in: namespace, collation: options.collation,
                maxTimeMS: options.maxTimeMS ?? environment.maxTimeMS)
        }
        return ["count": Self.number(count)]
    }

    private func distinct(_ arguments: BSONDocument) throws -> BSONDocument {
        let namespace = try Self.namespace(arguments)
        let field = arguments["field"]?.asString ?? ""
        let filter = arguments["filter"]?.asDocument ?? [:]
        let options = try Self.readOptions(arguments)
        log(.call, "\(namespace).distinct(\(ShellSyntax.quoted(field)))")
        // A cursor on the run's session, since that's where an aggregation can take a collation.
        var spec = ScriptCursorSpec(namespace: namespace, kind: .aggregate)
        spec.pipeline = QueryRunner.distinctPipeline(field: field, filter: filter, limit: Self.distinctLimit)
        spec.collation = options.collation
        spec.maxTimeMS = options.maxTimeMS
        let documents = try read(ScriptCursor(spec: spec))
        if documents.count >= Self.distinctLimit {
            log(
                .warning,
                String(
                    localized: "scriptEngine.distinctLimited",
                    defaultValue: "distinct returned the first \(Self.distinctLimit) values only."))
        }
        return ["values": .array(BSONDocument(array: documents.compactMap { $0["value"] }))]
    }

    static let distinctLimit = 100_000

    private func explain(_ arguments: BSONDocument) throws -> BSONDocument {
        guard
            let spec = ScriptCursorSpec(
                [
                    "namespace": arguments["namespace"] ?? [:], "kind": arguments["kind"] ?? "find",
                    "spec": arguments["spec"] ?? [:],
                ])
        else { throw ScriptError(message: "Invalid cursor") }
        try Self.checkOptions(arguments["spec"]?.asDocument ?? [:], of: spec.kind)
        try Self.check(spec.namespace)
        // executionStats runs the pipeline, and a write stage would write without a confirmation.
        guard !spec.writesData else {
            throw ScriptError(
                message: String(
                    localized: "scriptEngine.noExplainWrites",
                    defaultValue: "explain() of a pipeline with $out or $merge isn't allowed: it would run the write."))
        }
        let target: ExplainTarget
        switch spec.kind {
        case .find:
            target = .find(
                FindQuery(
                    filter: spec.filter, projection: spec.projection, sort: spec.sort, collation: spec.collation,
                    skip: spec.skip, limit: spec.limit ?? 0))
        case .aggregate:
            // An explained pipeline can't carry a collation, and without it the plan would be another query's.
            guard spec.collation == nil else {
                throw ScriptError(
                    message: String(
                        localized: "scriptEngine.noExplainCollation",
                        defaultValue:
                            "explain() of an aggregation with a collation isn't supported in Tallhorn scripts yet."
                    ))
            }
            target = .aggregate(spec.pagedPipeline, allowDiskUse: spec.allowDiskUse)
        }
        let namespace = spec.namespace
        // executionStats runs the query, so it gets the query's time limit.
        let maxTimeMS = spec.maxTimeMS ?? environment.maxTimeMS
        let plan = try wait { [environment] in
            try await environment.client.explain(target, in: namespace, maxTimeMS: maxTimeMS)
        }
        return ["plan": .document(plan)]
    }

    // MARK: Writes (each one confirmed first)

    private func insert(_ arguments: BSONDocument) throws -> BSONDocument {
        let namespace = try Self.namespace(arguments)
        guard case .array(let list)? = arguments["documents"] else {
            throw ScriptError(
                message: String(
                    localized: "scriptEngine.insertManyExpects",
                    defaultValue: "insertMany expects an array of documents."))
        }
        let documents = try list.map { item -> BSONDocument in
            guard case .document(let document) = item.value else {
                throw ScriptError(
                    message: String(
                        localized: "scriptEngine.insertExpects",
                        defaultValue: "insertOne and insertMany expect documents."))
            }
            return document
        }
        guard !documents.isEmpty else {
            throw ScriptError(
                message: String(
                    localized: "scriptEngine.insertNothing", defaultValue: "insertMany needs at least one document."))
        }
        try Self.checkInsertOptions(arguments)
        try confirm(.insert(namespace, documents: documents), affectedCount: Int64(documents.count))
        let ids = try writing(to: namespace) {
            try wait { [environment] in
                try await environment.client.insert(documents, into: namespace, maxTimeMS: environment.maxTimeMS)
            }
        }
        log(
            .info,
            String(localized: "scriptEngine.inserted", defaultValue: "\(namespace.description): inserted \(ids.count)"))
        if arguments["many"] == .bool(true) {
            let keyed = ids.enumerated().map { (String($0.offset), $0.element) }
            return ["acknowledged": true, "insertedIds": .document((try? BSONDocument(keyed)) ?? [:])]
        }
        return ["acknowledged": true, "insertedId": ids.first ?? .null]
    }

    private func update(_ arguments: BSONDocument) throws -> BSONDocument {
        let namespace = try Self.namespace(arguments)
        let filter = try Self.writeFilter(arguments)
        try Self.checkWriteOptions(arguments)
        guard case .document(let update)? = arguments["update"] else {
            if case .array? = arguments["update"] { throw Self.unsupported("updatePipeline") }
            throw ScriptError(
                message: String(
                    localized: "scriptEngine.updateExpects",
                    defaultValue: "updateOne and updateMany expect an update document such as { $set: { … } }."))
        }
        // Without operators the server would replace each matching document (and `{}` would empty it): refuse it
        // before anything is counted, confirmed or sent, as mongosh does.
        do { try WriteDocumentRules.checkUpdate(update) } catch { throw ScriptError(message: Self.message(for: error)) }
        let multi = arguments["multi"] == .bool(true)
        let affected = multi ? try countMatching(filter, in: namespace) : nil
        try confirm(
            .update(namespace, filter: filter, update: .document(update), multi: multi), affectedCount: affected)
        let result = try writing(to: namespace) {
            try wait { [environment] in
                try await environment.client.update(
                    filter, with: update, in: namespace, multi: multi, maxTimeMS: environment.maxTimeMS)
            }
        }
        log(
            .info,
            String(
                localized: "scriptEngine.updated",
                defaultValue: "\(namespace.description): matched \(result.matched), modified \(result.modified)"))
        return [
            "acknowledged": true, "matchedCount": Self.number(result.matched),
            "modifiedCount": Self.number(result.modified),
        ]
    }

    private func replace(_ arguments: BSONDocument) throws -> BSONDocument {
        let namespace = try Self.namespace(arguments)
        let filter = try Self.writeFilter(arguments)
        try Self.checkWriteOptions(arguments)
        guard case .document(let replacement)? = arguments["replacement"] else {
            throw ScriptError(
                message: String(
                    localized: "scriptEngine.replaceExpects", defaultValue: "replaceOne expects a replacement document."
                ))
        }
        // With operators the server would run it as an update instead.
        do { try WriteDocumentRules.checkReplacement(replacement) } catch {
            throw ScriptError(message: Self.message(for: error))
        }
        try confirm(.replace(namespace, filter: filter, replacement: replacement), affectedCount: nil)
        let result = try writing(to: namespace) {
            try wait { [environment] in
                try await environment.client.replace(
                    filter, with: replacement, in: namespace, maxTimeMS: environment.maxTimeMS)
            }
        }
        log(
            .info,
            String(
                localized: "scriptEngine.updated",
                defaultValue: "\(namespace.description): matched \(result.matched), modified \(result.modified)"))
        return [
            "acknowledged": true, "matchedCount": Self.number(result.matched),
            "modifiedCount": Self.number(result.modified),
        ]
    }

    private func delete(_ arguments: BSONDocument) throws -> BSONDocument {
        let namespace = try Self.namespace(arguments)
        try Self.checkWriteOptions(arguments)
        let filter = try Self.writeFilter(arguments)
        let multi = arguments["multi"] == .bool(true)
        let affected = multi ? try countMatching(filter, in: namespace) : nil
        try confirm(.delete(namespace, filter: filter, multi: multi), affectedCount: affected)
        let deleted = try writing(to: namespace) {
            try wait { [environment] in
                try await environment.client.delete(
                    filter, in: namespace, multi: multi, maxTimeMS: environment.maxTimeMS)
            }
        }
        log(
            .info,
            String(localized: "scriptEngine.deleted", defaultValue: "\(namespace.description): deleted \(deleted)"))
        return ["acknowledged": true, "deletedCount": Self.number(deleted)]
    }

    private func createIndex(_ arguments: BSONDocument) throws -> BSONDocument {
        let namespace = try Self.namespace(arguments)
        guard let keys = arguments["keys"]?.asDocument, !keys.isEmpty else {
            throw ScriptError(
                message: String(
                    localized: "scriptEngine.createIndexExpects",
                    defaultValue: "createIndex expects the index keys, such as { status: 1 }."))
        }
        let options = arguments["options"]?.asDocument ?? [:]
        try confirm(.createIndex(namespace, keys: keys, options: options), affectedCount: nil)
        let name = try writing(to: namespace) {
            try wait { [environment] in
                try await environment.client.createIndex(
                    keys: keys, options: options, in: namespace, maxTimeMS: environment.maxTimeMS)
            }
        }
        return ["name": .string(name)]
    }

    private func dropIndex(_ arguments: BSONDocument) throws -> BSONDocument {
        let namespace = try Self.namespace(arguments)
        let name = arguments["name"]?.asString ?? ""
        try confirm(.dropIndex(namespace, name: name), affectedCount: nil)
        try writing(to: namespace) {
            try wait { [environment] in
                try await environment.client.dropIndex(named: name, in: namespace, maxTimeMS: environment.maxTimeMS)
            }
        }
        return ["ok": 1]
    }

    private func countMatching(_ filter: BSONDocument, in namespace: MongoNamespace) throws -> Int64 {
        try wait { [environment] in
            try await environment.client.count(filter, in: namespace, maxTimeMS: environment.maxTimeMS)
        }
    }

    private func confirm(_ operation: DatabaseOperation, affectedCount: Int64?) throws {
        do {
            try wait { [environment] in try await environment.confirm(operation, affectedCount) }
        } catch let declined as ScriptError {
            if refusal == nil { refusal = declined }
            throw declined
        }
    }

    // MARK: Helpers

    /// Runs async work and blocks this (the script's own) thread until it's done. Work that completed is returned
    /// even if a cancel arrived meanwhile; the next call stops the script. (A cancel usually returns the run at once,
    /// so a write still in flight is reported by `reportInterruptedWrite`, not by its own console line.)
    private func wait<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) throws -> T {
        try checkCancelled()
        let box = Mutex<Result<T, any Error>?>(nil)
        let semaphore = DispatchSemaphore(value: 0)
        let task = Task {
            let result: Result<T, any Error>
            do { result = .success(try await work()) } catch { result = .failure(error) }
            box.withLock { $0 = result }
            semaphore.signal()
        }
        current.withLock { $0 = task }
        if isCancelled.withLock({ $0 }) { task.cancel() }
        semaphore.wait()
        current.withLock { $0 = nil }
        switch box.withLock({ $0 }) {
        case .success(let value)?: return value
        case .failure(let error)?:
            try checkCancelled()
            switch error {
            case let error as ScriptError: throw error
            case let error as Problem: throw ScriptError(message: Self.message(for: error))
            default: throw ScriptError(message: String(describing: error))
            }
        case nil: throw Self.cancelled
        }
    }

    /// Runs cleanup on this thread and waits for it, ignoring cancellation.
    private func blockOn(_ work: @escaping @Sendable () async -> Void) {
        let semaphore = DispatchSemaphore(value: 0)
        Task {
            await work()
            semaphore.signal()
        }
        semaphore.wait()
    }

    private func checkCancelled() throws {
        if isCancelled.withLock({ $0 }) { throw Self.cancelled }
    }

    private func sleep(milliseconds: Int64) throws {
        var remaining = max(0, milliseconds)
        while remaining > 0 {
            try checkCancelled()
            let step = min(remaining, 50)
            Thread.sleep(forTimeInterval: Double(step) / 1_000)
            remaining -= step
        }
    }

    private func format(_ payload: String) throws -> String {
        let value = try ShellParser().parseValue(payload)
        if case .document(let document) = value { return ShellSyntax.render(document) }
        if case .string(let string) = value { return string }
        return ShellSyntax.render(value, style: .pretty(indent: 2))
    }

    /// A problem as one line: its title, what happened and, when there is one, what to do (a failed insertMany says
    /// there how many documents went in before the failure, so a retry doesn't insert them twice).
    static func message(for problem: Problem) -> String {
        let headline = [problem.title, problem.message].filter { !$0.isEmpty }.joined(separator: ": ")
        guard let suggestion = problem.recoverySuggestion, !suggestion.isEmpty else { return headline }
        return headline.isEmpty ? suggestion : headline + " " + suggestion
    }

    static func readSummary(_ count: Int) -> String {
        String(
            AttributedString(localized: "scriptEngine.read", defaultValue: "read ^[\(count) document](inflect: true)")
                .characters)
    }

    static func document(_ payload: String) throws -> BSONDocument {
        do {
            return try ShellParser().parseDocument(payload)
        } catch {
            throw ScriptError(message: error.message)
        }
    }

    /// A write's filter, which must be a document. Anything else (an ObjectId passed on its own, a string, nothing
    /// at all) is refused, never read as `{}`: `deleteMany(userId)` would delete every document.
    static func writeFilter(_ arguments: BSONDocument) throws -> BSONDocument {
        guard case .document(let filter)? = arguments["filter"] else {
            throw ScriptError(
                message: String(
                    localized: "scriptEngine.filterExpects",
                    defaultValue:
                        "A write expects a filter document such as { _id: … } first. To match every document, pass {}."
                ))
        }
        return filter
    }

    static func namespace(_ arguments: BSONDocument) throws -> MongoNamespace {
        guard let namespace = arguments["namespace"]?.asDocument, let database = namespace["database"]?.asString,
            let collection = namespace["collection"]?.asString
        else { throw ScriptError(message: "Missing namespace") }
        let checked = MongoNamespace(database: database, collection: collection)
        try check(checked)
        return checked
    }

    /// Refuses a name that can't be what it looks like, before anything is asked or sent. The driver takes names as C
    /// strings, so a null character ends them early: `getSiblingDB("prod\0_sandbox")` would be confirmed as one database
    /// and written in `prod`. Empty names, and database names the server refuses anyway, are refused too.
    static func check(_ namespace: MongoNamespace) throws {
        _ = try checkedDatabase(namespace.database)
        let collection = namespace.collection
        guard !collection.isEmpty, !collection.unicodeScalars.contains("\0") else {
            let name = ShellSyntax.quoted(collection)
            throw ScriptError(
                message: String(
                    localized: "scriptEngine.invalidCollectionName",
                    defaultValue:
                        "\(name) isn't a valid collection name: a collection name can't be empty or contain a null character."
                ))
        }
    }

    /// `name` when it's a database name the server would use as written.
    static func checkedDatabase(_ name: String) throws -> String {
        let forbidden: Set<Unicode.Scalar> = ["\0", "/", "\\", ".", "\"", "$", " "]
        guard !name.isEmpty, !name.unicodeScalars.contains(where: forbidden.contains) else {
            let quoted = ShellSyntax.quoted(name)
            throw ScriptError(
                message: String(
                    localized: "scriptEngine.invalidDatabaseName",
                    defaultValue:
                        "\(quoted) isn't a valid database name: a database name can't be empty or contain /, \\, ., \", $, a space or a null character."
                ))
        }
        return name
    }

    static func number(_ value: Int64) -> BSONValue {
        Int32(exactly: value).map(BSONValue.int32) ?? .int64(value)
    }

    static func integer(_ value: BSONValue) -> Int64? { ExplainSummarizer.integer(value) }

    /// Write options Bison can't honour are refused, so a write never does something other than what was asked
    /// (a collation or arrayFilters changes which documents match). `upsert: false` is the default and passes.
    static func checkWriteOptions(_ arguments: BSONDocument) throws {
        for element in arguments["options"]?.asDocument ?? [:] {
            switch (element.key, element.value) {
            case ("upsert", .bool(false)): continue
            case ("upsert", _): throw unsupported("upsert")
            default: throw unsupportedOption(element.key)
            }
        }
    }

    /// Insert options as mongosh takes them. Bison inserts in order and validates documents, so `ordered: true` and
    /// `bypassDocumentValidation: false` (the defaults) pass; anything else would insert differently and is refused.
    static func checkInsertOptions(_ arguments: BSONDocument) throws {
        for element in arguments["options"]?.asDocument ?? [:] {
            switch (element.key, element.value) {
            case ("ordered", .bool(true)), ("bypassDocumentValidation", .bool(false)): continue
            case ("ordered", .bool(false)):
                throw ScriptError(
                    message: String(
                        localized: "scriptEngine.noUnorderedInsert",
                        defaultValue:
                            "Unordered inserts aren't supported in scripts yet: insertMany stops at the first document that fails."
                    ))
            default: throw unsupportedOption(element.key)
            }
        }
    }

    /// The options a read honours: a collation (it changes which documents match, so it goes to the server) and a
    /// time limit. Anything else is refused rather than silently dropped.
    struct ReadOptions {
        var collation: BSONDocument?
        var maxTimeMS: Int32?
    }

    static func readOptions(_ arguments: BSONDocument) throws -> ReadOptions {
        var options = ReadOptions()
        for element in arguments["options"]?.asDocument ?? [:] {
            switch (element.key, element.value) {
            case ("collation", .document(let collation)): options.collation = collation
            case ("maxTimeMS", let value) where integer(value) != nil:
                options.maxTimeMS = integer(value).map { Int32(clamping: $0) }
            case ("collation", _), ("maxTimeMS", _): throw invalidOption(element.key)
            default: throw unsupportedOption(element.key)
            }
        }
        return options
    }

    /// `ISODate("…")` as the statement parser reads it, so scripts and single statements agree (no offset means UTC;
    /// "T", "t" or a space separates date and time).
    static func isoDate(_ text: String) throws -> BSONValue {
        do {
            return try ShellParser().parseValue("ISODate(\(ShellSyntax.quoted(text)))")
        } catch {
            throw ScriptError(message: error.message)
        }
    }

    static func unsupportedOption(_ key: String) -> ScriptError {
        ScriptError(
            message: String(
                localized: "scriptEngine.unsupportedOption",
                defaultValue: "The \(key) option isn't supported in Tallhorn scripts yet."))
    }

    /// Refuses a cursor setting its kind doesn't honour (a find's sort on an aggregation, an aggregation's
    /// allowDiskUse on a find, a hint on either), so nothing a script asks of a cursor is silently dropped.
    static func checkOptions(_ spec: BSONDocument, of kind: ScriptCursorSpec.Kind) throws {
        let known = ScriptCursorSpec.knownKeys(kind)
        guard let key = spec.keys.first(where: { !known.contains($0) }) else { return }
        if kind == .aggregate, let stage = ScriptCursorSpec.stageForFindOption[key] {
            throw ScriptError(
                message: String(
                    localized: "scriptEngine.aggregateOption",
                    defaultValue: "aggregate() doesn't take \(key): add a \(stage) stage to the pipeline instead."))
        }
        if kind == .find, ScriptCursorSpec.knownKeys(.aggregate).contains(key) {
            throw ScriptError(
                message: String(
                    localized: "scriptEngine.findOption",
                    defaultValue: "find() doesn't take \(key) in Tallhorn scripts: use aggregate() for that."))
        }
        throw unsupportedOption(key)
    }

    static let writePipelineResult = ScriptError(
        message: String(
            localized: "scriptEngine.writePipelineResult",
            defaultValue: "A pipeline with $out or $merge can't be shown in Results."))

    static func invalidOption(_ key: String) -> ScriptError {
        ScriptError(
            message: String(
                localized: "scriptEngine.invalidOption",
                defaultValue: "The \(key) option has a value of the wrong type."))
    }

    /// Keeps one console line or error message readable (and the console's memory bounded).
    static func truncated(_ text: String, limit: Int = 10_000) -> String {
        guard text.count > limit else { return text }
        let hidden = text.count - limit
        return String(text.prefix(limit))
            + String(localized: "scriptEngine.truncated", defaultValue: "… (\(hidden) more characters)")
    }

    static func unsupported(_ what: String) -> ScriptError {
        let message: String =
            switch what {
            case "upsert":
                String(
                    localized: "scriptEngine.noUpsert",
                    defaultValue: "Upserts aren't supported in scripts yet. Insert the document when no match exists.")
            case "updatePipeline":
                String(
                    localized: "scriptEngine.noUpdatePipeline",
                    defaultValue: "Update pipelines aren't supported in scripts yet; use an update document ($set…).")
            case "runCommand":
                String(
                    localized: "scriptEngine.noRunCommand",
                    defaultValue:
                        "Tallhorn scripts can't run raw commands: each operation must be one Tallhorn can check and confirm."
                )
            default:
                String(
                    localized: "scriptEngine.noDrop",
                    defaultValue: "Tallhorn scripts can't drop or rename collections or databases.")
            }
        return ScriptError(message: message)
    }

    /// A `getIndexes()` entry: the server's own listIndexes document, or one built from what the client knows.
    static func indexDocument(_ index: IndexInfo) -> BSONDocument {
        if index.raw["name"] != nil, index.raw["key"] != nil { return index.raw }
        var fields: [(String, BSONValue)] = [
            ("v", .int32(2)), ("key", .document(index.keys)), ("name", .string(index.name)),
        ]
        if index.isUnique { fields.append(("unique", true)) }
        if index.isSparse { fields.append(("sparse", true)) }
        if let ttl = index.expireAfterSeconds { fields.append(("expireAfterSeconds", number(ttl))) }
        if index.isHidden { fields.append(("hidden", true)) }
        return (try? BSONDocument(fields)) ?? [:]
    }

    static func document(_ stats: CollectionStats) -> BSONDocument {
        var fields: [(String, BSONValue)] = []
        func add(_ key: String, _ value: Int64?) { if let value { fields.append((key, number(value))) } }
        add("count", stats.count)
        add("size", stats.dataSize)
        add("storageSize", stats.storageSize)
        add("freeStorageSize", stats.freeStorageSize)
        add("nindexes", stats.indexCount)
        add("totalIndexSize", stats.indexSize)
        fields.append(("shards", .int32(Int32(clamping: stats.shards))))
        return (try? BSONDocument(fields)) ?? [:]
    }

    static func document(_ stats: DatabaseStats) -> BSONDocument {
        var fields: [(String, BSONValue)] = []
        func add(_ key: String, _ value: Int64?) { if let value { fields.append((key, number(value))) } }
        add("collections", stats.collections)
        add("views", stats.views)
        add("objects", stats.objects)
        add("dataSize", stats.dataSize)
        add("storageSize", stats.storageSize)
        add("indexes", stats.indexes)
        add("indexSize", stats.indexSize)
        return (try? BSONDocument(fields)) ?? [:]
    }
}
