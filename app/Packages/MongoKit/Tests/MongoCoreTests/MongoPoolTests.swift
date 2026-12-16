import BSONCore
import Foundation
import MongoTestSupport
import SuiteTestSupport
import Testing

@testable import MongoCore

// MARK: - No server needed

@Test("connection strings with control characters are refused before reaching libmongoc")
func controlCharactersRefused() {
    for uri in ["mongodb://h:1/\u{0}?tls=true", "mongodb://h:1/?appName=a\nb"] {
        #expect(throws: MongoError.self) { _ = try MongoPool(uri: uri) }
    }
}

@Test("an invalid connection string fails when the pool is created")
func invalidURI() {
    #expect(throws: MongoError.self) { _ = try MongoPool(uri: "http://nope") }
}

@Test("an unreachable host fails fast with a 'can't reach' problem", .spec("CONN-06"))
func unreachableHost() async throws {
    let pool = try MongoPool(
        uri: "mongodb://127.0.0.1:1/?connectTimeoutMS=200",
        configuration: MongoPool.Configuration(serverSelectionTimeoutMS: 300))
    let started = ContinuousClock.now
    let error = await #expect(throws: MongoError.self) { _ = try await pool.hello() }
    #expect(ContinuousClock.now - started < .seconds(5))
    #expect(error?.problem(host: "127.0.0.1:1").title == "Can't reach 127.0.0.1:1")
    await pool.close()
    await pool.close()  // idempotent
}

@Test("closing a pool that never connected returns cleanly and later calls are cancelled")
func closeUnused() async throws {
    let pool = try MongoPool(uri: "mongodb://127.0.0.1:1")
    await pool.close()
    await #expect(throws: CancellationError.self) { _ = try await pool.hello() }
}

@Test("the driver version is the pinned libmongoc")
func driverVersion() {
    #expect(MongoRuntime.driverVersion.hasPrefix("2."))
}

// MARK: - Closing (C6) and pool size (H16), no server needed

@Test("closing the pool shuts down the workers it made, closing their cursors, and refuses new ones")
func closeShutsDownMadeWorkers() async throws {
    let pool = try MongoPool(uri: "mongodb://127.0.0.1:1")
    let worker = try pool.makeWorker(name: "script")
    // Opening a cursor takes a client from the pool without contacting a server.
    let token = try await worker.openFindCursor(database: "d", collection: "c", filter: [:])
    #expect(await worker.openCursorCount == 1)
    await pool.close()
    #expect(await worker.openCursorCount == 0)
    await #expect(throws: CancellationError.self) { _ = try await worker.nextBatch(token, max: 1) }
    await #expect(throws: CancellationError.self) {
        _ = try await worker.openFindCursor(database: "d", collection: "c", filter: [:])
    }
    #expect(throws: CancellationError.self) { _ = try pool.makeWorker(name: "late") }
    await pool.retire(worker)  // already shut down: nothing happens
}

@Test("extra workers are capped, and retiring one makes room")
func extraWorkersAreCapped() async throws {
    let pool = try MongoPool(uri: "mongodb://127.0.0.1:1", configuration: MongoPool.Configuration(maxExtraWorkers: 2))
    let first = try pool.makeWorker(name: "a")
    _ = try pool.makeWorker(name: "b")
    let error = #expect(throws: MongoError.self) { _ = try pool.makeWorker(name: "c") }
    #expect(error?.message.contains("2 exports or scripts") == true)
    await pool.retire(first)
    _ = try pool.makeWorker(name: "c")
    await pool.close()
}

@Test("TLS is read as libmongoc reads it: tls, ssl, and SRV by default")
func tlsFromTheURI() {
    #expect(!MongoPool.usesTLS("mongodb://h"))
    #expect(MongoPool.usesTLS("mongodb://h/?tls=true") && MongoPool.usesTLS("mongodb://h/?ssl=true"))
    #expect(MongoPool.usesTLS("mongodb+srv://cluster0.example.net"))
    #expect(!MongoPool.usesTLS("mongodb+srv://cluster0.example.net/?tls=false"))
    #expect(!MongoPool.usesTLS("not a uri"))
}

// QA F-M2-3: Test Connection's Connect step took 600 ms against a local server, 500 of them closing its pool.
@Test("a polling pool asks libmongoc to poll, unless the URI chooses; automatic leaves libmongoc's default")
func serverMonitoringMode() {
    let polling = MongoPool.Configuration(serverMonitoring: .polling)
    let option = "servermonitoringmode"
    #expect(MongoPool.configuredOption(option, of: "mongodb://h", configuration: polling) == "poll")
    #expect(
        MongoPool.configuredOption(option, of: "mongodb://h/?serverMonitoringMode=stream", configuration: polling)
            == "stream")
    #expect(MongoPool.configuredOption(option, of: "mongodb://h", configuration: MongoPool.Configuration()) == nil)
    #expect(MongoPool.configuredOption("appname", of: "mongodb://h", configuration: polling) == "Tallhorn")
    #expect(MongoPool.configuredOption(option, of: "bad", configuration: polling) == nil)
}

@Test("the pool holds one client per worker, whatever maxPoolSize the URI asks for, and a full pool never blocks")
func poolSizeCoversEveryWorker() async throws {
    for uri in ["mongodb://127.0.0.1:1/?maxPoolSize=1", "mongodb://127.0.0.1:1/?maxPoolSize=500"] {
        let pool = try MongoPool(uri: uri, configuration: MongoPool.Configuration(maxExtraWorkers: 2))
        // The fixed workers (the readers, metadata, control) and the 2 extra ones.
        var clients = try (0..<(MongoPool.fixedWorkers + 2)).map { _ in try pool.handle.pop() }
        let error = #expect(throws: MongoError.self) { clients.append(try pool.handle.pop()) }
        #expect(error?.message.isEmpty == false)
        clients.forEach(pool.handle.push)
        await pool.close()
        #expect(throws: CancellationError.self) { _ = try pool.handle.pop() }
    }
}

// MARK: - Cancellation (M17)

@Test("an operation that completes after a cancel arrives returns its result")
func completedOperationIsKept() async throws {
    let pool = try MongoPool(
        uri: "mongodb://127.0.0.1:1/?connectTimeoutMS=200",
        configuration: MongoPool.Configuration(serverSelectionTimeoutMS: 300))
    let task = Task {
        try await pool.cancellable(OperationOptions()) { () async throws -> Int in
            withUnsafeCurrentTask { $0?.cancel() }  // the cancel arrives while the operation runs
            return 42  // ...but it completed: an applied write must not be reported as cancelled
        }
    }
    #expect(try await task.value == 42)
    await pool.close()
}

@Test("an operation isn't started for a task that's already cancelled")
func cancelledTaskDoesNotStart() async throws {
    let pool = try MongoPool(uri: "mongodb://127.0.0.1:1")
    let started = Flag()
    let task = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try await pool.cancellable(OperationOptions()) { () async throws -> Int in
            started.set()
            return 1
        }
    }
    await #expect(throws: CancellationError.self) { _ = try await task.value }
    #expect(!started.isSet)
    await pool.close()
}

// MARK: - hello on MongoDB 4.4.0 and 4.4.1 (L37)

@Test("hello falls back to isMaster on servers that predate it (MongoDB 4.4.0 and 4.4.1)")
func helloFallsBackToIsMaster() async throws {
    var commands: [String] = []
    let reply = try await MongoPool.hello { command in
        commands.append(command.keys[0])
        guard command["isMaster"] != nil else {
            throw MongoError(domain: .server, code: 59, message: "no such command: 'hello'")
        }
        return ["ismaster": true, "ok": 1]
    }
    #expect(reply["ismaster"] == .bool(true))
    #expect(commands == ["hello", "isMaster"])

    let modern = try await MongoPool.hello { _ in ["isWritablePrimary": true] }
    #expect(modern["isWritablePrimary"] == .bool(true))
    await #expect(throws: MongoError.self) {
        _ = try await MongoPool.hello { _ in throw MongoError(domain: .server, code: 13, message: "not allowed") }
    }
}

// MARK: - Killing on the right server (M21)

@Test("cancel looks for operations on data-bearing servers and routers only")
func killTargets() {
    for type in ["Standalone", "Mongos", "RSPrimary", "RSSecondary", "RSOther", "LoadBalancer"] {
        #expect(MongoWorker.runsOperations(serverType: type), "\(type)")
    }
    for type in ["Unknown", "RSArbiter", "RSGhost", "PossiblePrimary"] {
        #expect(!MongoWorker.runsOperations(serverType: type), "\(type)")
    }
}

@Test("a kill counts only once the server shows the operation gone or being killed")
func killConfirmation() {
    let ops: [BSONValue] = [.int32(7), .int32(8)]
    #expect(MongoWorker.confirmedKills(of: ops, remaining: []) == 2)
    #expect(MongoWorker.confirmedKills(of: ops, remaining: [["opid": 7, "killPending": true]]) == 2)
    #expect(MongoWorker.confirmedKills(of: ops, remaining: [["opid": 7]]) == 1)
    #expect(MongoWorker.confirmedKills(of: ops, remaining: [["opid": 7], ["opid": 8, "killPending": false]]) == 0)
}

@Test("server errors map to specific problems")
func problemMapping() {
    func server(_ code: UInt32) -> MongoError {
        MongoError(domain: .server, rawDomain: 17, code: code, message: "m")
    }
    #expect(server(18).problem(host: "h").title == "Sign-in to h failed")
    #expect(server(13).problem(host: "h").title == "Not allowed")
    #expect(server(50).problem(host: "h").title == "The query took too long")
    let other = server(2).problem(host: "h")
    #expect(other.title == "The server returned an error" && other.message == "m")
    #expect(MongoError(domain: .client, code: 1, message: "x").problem(host: "h").title.contains("driver"))
    #expect(server(59).description == "m (server code 59)")
    let unconfirmed = MongoError(domain: .writeConcern, code: 100, message: "Not enough data-bearing nodes")
        .problem(host: "h")
    #expect(unconfirmed.title == "The write wasn't confirmed")
    #expect(unconfirmed.message == "Not enough data-bearing nodes")
    #expect(unconfirmed.recoverySuggestion?.contains("wtimeoutMS") == true)
}

// MARK: - Against a real deployment

@Test("reads go to the least busy reader, the first of them on a tie", .spec("DSH-04"))
func leastBusyReader() {
    #expect(MongoPool.leastBusy([0, 0, 0, 0]) == 0)  // all idle: the interactive worker
    #expect(MongoPool.leastBusy([1, 0, 0, 0]) == 1)
    #expect(MongoPool.leastBusy([1, 1, 0, 1]) == 2)
    #expect(MongoPool.leastBusy([2, 1, 1, 3]) == 1)
    #expect(MongoPool.leastBusy([]) == 0)
    #expect(MongoPool.fixedWorkers == MongoPool.readerCount + 2)
}

@Suite(.integrationOnly, .serialized)
struct MongoPoolIntegrationTests {
    static func pool() async throws -> MongoPool {
        try await MongoPool.open(uri: try await TestCluster.shared().uri)
    }

    @Test("reachability follows a server that goes away and comes back", .spec("UI-02"), .timeLimit(.minutes(2)))
    func reachabilityRecovers() async throws {
        // QA review D11: only the first "unreachable" was tested, never the way back.
        let uri = try await TestCluster.shared().uri
        let hostList = uri.split(separator: "/")[1].split(separator: ",")
        let target = try #require(hostList.first.flatMap { Int($0.split(separator: ":").last ?? "") })
        var proxy = TestTCPProxy(to: target)
        let port = proxy.port
        let pool = try await MongoPool.open(
            uri: "mongodb://127.0.0.1:\(port)/?directConnection=true&serverSelectionTimeoutMS=2000"
                + "&heartbeatFrequencyMS=500")
        var updates = pool.reachability().makeAsyncIterator()
        #expect(await updates.next() == true)
        _ = try await pool.hello()  // the monitors find the server through the proxy
        proxy.stop()
        #expect(await updates.next() == false)
        proxy = TestTCPProxy(to: target, port: port)
        #expect(await updates.next() == true)
        await pool.close()
        proxy.stop()
    }

    @Test("hello, listDatabases, listCollections, find and count round-trip exact BSON", .spec("DOC-01"))
    func roundTrip() async throws {
        let pool = try await Self.pool()
        let database = TestCluster.uniqueDatabaseName()
        defer { Task { _ = try? await pool.interactive.runCommand(["dropDatabase": 1], database: database) } }

        let hello = try await pool.hello()
        #expect(hello["isWritablePrimary"] == .bool(true))

        let big: Int64 = 9_007_199_254_740_993
        let documents = try (0..<5).map { index in
            try BSONDocument([
                ("_id", .int32(Int32(index))), ("big", .int64(big)), ("decimal", .decimal128(Decimal128("1.10")!)),
            ])
        }
        let insert = try BSONDocument([
            ("insert", .string("items")), ("documents", .array(BSONDocument(array: documents.map { .document($0) }))),
        ])
        _ = try await pool.interactive.runCommand(insert, database: database)
        _ = try await pool.interactive.runCommand(
            ["create": "items_view", "viewOn": "items", "pipeline": .array(BSONDocument(array: []))],
            database: database)

        let names = try await pool.listDatabases().compactMap { info -> String? in
            if case .string(let name) = info["name"] { name } else { nil }
        }
        #expect(names.contains(database))

        let collections = try await pool.metadata.listCollections(database: database)
        #expect(
            Set(collections.compactMap { if case .string(let n) = $0["name"] { n } else { nil } }) == [
                "items", "items_view", "system.views",  // the raw catalog; BisonDriver hides system.*
            ])

        let found = try await pool.interactive.find(
            database: database, collection: "items", filter: [:], options: ["sort": .document(["_id": 1]), "skip": 1],
            limit: 2)
        #expect(found.map { $0["_id"] } == [BSONValue.int32(1), .int32(2)])
        #expect(found[0].bytes == documents[1].bytes)  // byte-identical: types and key order kept

        let count = try await pool.metadata.estimatedDocumentCount(database: database, collection: "items")
        #expect(count == 5)
        await pool.close()
    }

    @Test("aggregate stops reading at a byte budget, keeping the document that reaches it")
    func aggregateByteBudget() async throws {
        let pool = try await Self.pool()
        let database = TestCluster.uniqueDatabaseName()
        let documents = BSONDocument(array: (0..<20).map { .document(["i": .int32(Int32($0))]) })
        _ = try await pool.interactive.runCommand(
            ["insert": "sized", "documents": .array(documents)], database: database)
        let pipeline = BSONDocument(array: [.document(["$sort": ["i": 1]]), .document(["$project": ["_id": 0]])])
        let all = try await pool.aggregate(database: database, collection: "sized", pipeline: pipeline)
        #expect(all.count == 20)
        let size = all[0].byteCount
        let budgeted = try await pool.aggregate(
            database: database, collection: "sized", pipeline: pipeline, maxBytes: size * 3)
        #expect(budgeted.count == 3)
        _ = try? await pool.interactive.runCommand(["dropDatabase": 1], database: database)
        await pool.close()
    }

    @Test("find stops reading at a byte budget, keeping the document that reaches it", .spec("MCP-32"))
    func findByteBudget() async throws {
        let pool = try await Self.pool()
        let database = TestCluster.uniqueDatabaseName()
        let documents = BSONDocument(array: (0..<20).map { .document(["_id": .int32(Int32($0))]) })
        _ = try await pool.command(["insert": "sized", "documents": .array(documents)], database: database)
        let size = try #require(
            try await pool.find(database: database, collection: "sized", filter: [:], limit: 1).first
        )
        .byteCount
        let budgeted = try await pool.find(
            database: database, collection: "sized", filter: [:], options: ["sort": ["_id": 1]], limit: 0,
            maxBytes: size * 3)
        #expect(budgeted.map { $0["_id"] } == [.int32(0), .int32(1), .int32(2)])
        _ = try? await pool.command(["dropDatabase": 1], database: database)
        await pool.close()
    }

    @Test("write commands apply the URI's write concern, and an unconfirmed write throws", .spec("EDT-03"))
    func writeConcern() async throws {
        let uri = try await TestCluster.shared().uri
        let database = TestCluster.uniqueDatabaseName()
        let pool = try await MongoPool.open(uri: uri)
        let reply = try await pool.writeCommand(
            ["insert": "w", "documents": .array(BSONDocument(array: [.document(["_id": 1])]))], database: database)
        #expect(reply["n"] == .int32(1))
        // Three members can't acknowledge w: 5; `command` sends no write concern, so it doesn't notice.
        let strict = try await MongoPool.open(uri: Self.uri(uri, adding: "w=5&wtimeoutMS=2000"))
        let error = await #expect(throws: MongoError.self) {
            _ = try await strict.writeCommand(
                ["insert": "w", "documents": .array(BSONDocument(array: [.document(["_id": 2])]))], database: database)
        }
        #expect(error?.domain == .writeConcern)
        let unchecked = try await strict.command(
            ["insert": "w", "documents": .array(BSONDocument(array: [.document(["_id": 3])]))], database: database)
        #expect(unchecked["writeConcernError"] == nil)
        // Bison's own writes are always acknowledged: their replies say what happened.
        let fireAndForget = try await MongoPool.open(uri: Self.uri(uri, adding: "w=0"))
        let acknowledged = try await fireAndForget.writeCommand(
            ["insert": "w", "documents": .array(BSONDocument(array: [.document(["_id": 4])]))], database: database)
        #expect(acknowledged["n"] == .int32(1))
        _ = try await pool.command(["dropDatabase": 1], database: database)
        for pool in [fireAndForget, strict, pool] { await pool.close() }
    }

    @Test(
        "a small maxPoolSize in the URI never hangs: browsing, cancel and a stream all get a client",
        .timeLimit(.minutes(2)), arguments: [1, 2, 3])
    func smallPoolSize(maxPoolSize: Int) async throws {
        let uri = try await TestCluster.shared().uri
        let pool = try await MongoPool.open(uri: Self.uri(uri, adding: "maxPoolSize=\(maxPoolSize)"))
        let observer = try await Self.pool()
        let database = TestCluster.uniqueDatabaseName()
        #expect(try await pool.hello()["ok"] != nil)
        let documents = BSONDocument(array: (0..<2_500).map { .document(["i": .int32(Int32($0))]) })
        _ = try await pool.command(["insert": "items", "documents": .array(documents)], database: database)
        #expect(try await pool.find(database: database, collection: "items", filter: [:], limit: 3).count == 3)

        // Cancel needs the control worker's client to kill the query: it matches nothing, so no batch comes back for
        // a cancel check to stop at, and uncancelled it runs for about 50 s.
        let operation = OperationOptions()
        let slow = Task {
            try await pool.find(
                database: database, collection: "items", filter: ["$where": "sleep(20) && false"], limit: 0,
                operation: operation)
        }
        while try await Self.running(operation.comment, pool: observer) == 0 { await Task.yield() }
        let cancelled = ContinuousClock.now
        slow.cancel()
        await #expect(throws: CancellationError.self) { _ = try await slow.value }
        #expect(ContinuousClock.now - cancelled < .seconds(10))

        // A stream (export) needs a worker of its own.
        let streamed = try await pool.stream(
            database: database, collection: "items", source: .find(filter: [:], options: [:])
        ) { _ in }
        #expect(streamed == 2_500)

        _ = try await observer.command(["dropDatabase": 1], database: database)
        await observer.close()
        await pool.close()
    }

    @Test(
        "cancelling a read on a secondary kills it on that secondary", .spec("DOC-09"), .timeLimit(.minutes(2)))
    func cancelOnSecondary() async throws {
        let cluster = try await TestCluster.shared()
        let setup = try await Self.pool()
        let hello = try await setup.hello()
        // mongodb-runner's secondaries are passive (priority 0) members: secondaries all the same.
        let hosts = ["hosts", "passives"].flatMap { key -> [String] in
            guard case .array(let list)? = hello[key] else { return [] }
            return list.values.compactMap { if case .string(let host) = $0 { host } else { nil } }
        }
        try #require(hosts.count > 1, "a replica set with secondaries is needed")
        let database = TestCluster.uniqueDatabaseName()
        // Every member has the documents before a secondary reads them.
        let documents = BSONDocument(array: (0..<2_500).map { .document(["i": .int32(Int32($0))]) })
        _ = try await setup.command(
            [
                "insert": "items", "documents": .array(documents),
                "writeConcern": ["w": .int32(Int32(hosts.count))],
            ], database: database)
        var members: [MongoPool] = []
        for host in hosts { members.append(try await MongoPool.open(uri: "mongodb://\(host)/?directConnection=true")) }
        func running(_ comment: String) async throws -> Int {
            var total = 0
            for member in members { total += try await Self.running(comment, pool: member) }
            return total
        }

        let secondaries = try await MongoPool.open(uri: Self.uri(cluster.uri, adding: "readPreference=secondary"))
        // Matches nothing, so only a kill on the secondary ends it before its 50 s scan does.
        let operation = OperationOptions()
        let read = Task {
            try await secondaries.find(
                database: database, collection: "items", filter: ["$where": "sleep(20) && false"], limit: 0,
                operation: operation)
        }
        while try await running(operation.comment) == 0 { await Task.yield() }
        let cancelled = ContinuousClock.now
        read.cancel()
        await #expect(throws: CancellationError.self) { _ = try await read.value }
        #expect(ContinuousClock.now - cancelled < .seconds(10))  // uncancelled it would run for about 50 s
        #expect(try await running(operation.comment) == 0)

        _ = try await setup.command(["dropDatabase": 1], database: database)
        for pool in members + [secondaries, setup] { await pool.close() }
    }

    /// `uri` with one more option.
    static func uri(_ uri: String, adding option: String) -> String {
        uri + (uri.contains("?") ? "&" : uri.hasSuffix("/") ? "?" : "/?") + option
    }

    /// How many operations tagged `comment` the pool's server is running.
    static func running(_ comment: String, pool: MongoPool) async throws -> Int {
        let reply = try await pool.command(
            ["currentOp": 1, "command.comment": .string(comment)], database: "admin")
        guard case .array(let operations)? = reply["inprog"] else { return 0 }
        return operations.count
    }

    /// A dashboard runs four widgets at once (DSH-04), but every read went to one worker (one thread, one
    /// connection), so they ran one after another: four round trips to a remote server per batch of widgets.
    @Test("reads run side by side, one per reader", .spec("DSH-04"), .timeLimit(.minutes(2)))
    func readsRunSideBySide() async throws {
        let pool = try await Self.pool()
        let database = TestCluster.uniqueDatabaseName()
        _ = try await pool.interactive.runCommand(
            ["insert": "items", "documents": .array(BSONDocument(array: [.document(["a": 1])]))], database: database)
        let operation = OperationOptions()
        // Each read sleeps on the server until it's cancelled (the filter never matches).
        let reads = (0..<MongoPool.readerCount).map { _ in
            Task {
                try await pool.find(
                    database: database, collection: "items", filter: ["$where": "sleep(30000) && false"], limit: 0,
                    operation: operation)
            }
        }
        let deadline = ContinuousClock.now + .seconds(20)
        var running = 0
        while running < MongoPool.readerCount, ContinuousClock.now < deadline {
            // Asked on the metadata worker: a read of its own would take one of the readers.
            let reply = try await pool.metadata.runCommand(
                ["currentOp": 1, "command.comment": .string(operation.comment)], database: "admin")
            if case .array(let operations)? = reply["inprog"] { running = operations.count }
            await Task.yield()
        }
        #expect(running == MongoPool.readerCount)
        for read in reads { read.cancel() }
        for read in reads { await #expect(throws: CancellationError.self) { _ = try await read.value } }
        _ = try? await pool.interactive.runCommand(["dropDatabase": 1], database: database)
        await pool.close()
    }

    @Test("server errors keep their code and codeName")
    func serverErrors() async throws {
        let pool = try await Self.pool()
        let error = await #expect(throws: MongoError.self) {
            _ = try await pool.interactive.runCommand(["bisonNoSuchCommand": 1], database: "admin")
        }
        #expect(error?.domain == .server)
        #expect(error?.code == 59)
        #expect(error?.codeName == "CommandNotFound")
        await pool.close()
    }

    @Test("maxTimeMS is enforced by the server")
    func maxTime() async throws {
        let pool = try await Self.pool()
        let database = TestCluster.uniqueDatabaseName()
        _ = try await pool.interactive.runCommand(
            ["insert": "slow", "documents": .array(BSONDocument(array: [.document(["a": 1])]))], database: database)
        let error = await #expect(throws: MongoError.self) {
            _ = try await pool.interactive.find(
                database: database, collection: "slow", filter: ["$where": "sleep(300) || true"], options: [:],
                limit: 0, operation: OperationOptions(maxTimeMS: 1))
        }
        #expect(error?.code == 50)
        _ = try? await pool.interactive.runCommand(["dropDatabase": 1], database: database)
        await pool.close()
    }
}

@Test("codeName and error labels are read from the server reply")
func serverDetails() throws {
    let reply = try BSONDocument([
        ("ok", .double(0)), ("codeName", .string("WriteConflict")),
        ("errorLabels", .array(BSONDocument(array: [.string("TransientTransactionError"), .int32(1)]))),
    ])
    let details = MongoError.serverDetails(in: reply)
    #expect(details.codeName == "WriteConflict")
    #expect(details.labels == ["TransientTransactionError"])
    #expect(MongoError.serverDetails(in: nil).codeName == nil)
    #expect(MongoError.serverDetails(in: ["codeName": 1]).labels.isEmpty)
}

@Test(
    "per-operation socket timeouts add a grace period and saturate; an operation without a time limit has none",
    .spec("DOC-09"))
func socketTimeouts() {
    #expect(OperationOptions(maxTimeMS: 1_000).socketTimeoutMS == 6_000)
    #expect(OperationOptions(maxTimeMS: .max).socketTimeoutMS == .max)
    // libmongoc waits as long as it takes on -1 (0 would mean not at all): an index build isn't cut off at the
    // connection's 5 minutes while the server goes on building.
    #expect(OperationOptions(maxTimeMS: 0).socketTimeoutMS == -1)
    #expect(OperationOptions(maxTimeMS: -1).socketTimeoutMS == -1)
}

@Test("open() creates the pool off the caller's thread; a bad URI still throws MongoError")
func openAsync() async throws {
    await #expect(throws: MongoError.self) { _ = try await MongoPool.open(uri: "mongodb://") }
    let pool = try await MongoPool.open(uri: "mongodb://127.0.0.1:1/?socketTimeoutMS=1234")
    #expect(await pool.interactive.restoredSocketTimeoutMS == 1234)
    await pool.close()
}

@Test("validation, duplicate-key and view refusals are explained in plain words")
func refusalsExplained() throws {
    // QA F-M7-4: only "The server returned an error"; the failing rule sat in a tooltip.
    let validation = try BSONDocument([
        ("code", 121), ("errmsg", "Document failed validation"),
        (
            "errInfo",
            .document([
                "failingDocumentId": 1,
                "details": .document([
                    "operatorName": "$jsonSchema",
                    "schemaRulesNotSatisfied": .array(
                        BSONDocument(array: [
                            .document([
                                "operatorName": "properties",
                                "propertiesNotSatisfied": .array(
                                    BSONDocument(array: [
                                        .document([
                                            "propertyName": "name",
                                            "details": .array(
                                                BSONDocument(array: [
                                                    .document([
                                                        "operatorName": "bsonType",
                                                        "specifiedAs": ["bsonType": "string"],
                                                        "reason": "type did not match", "consideredValue": 123,
                                                    ])
                                                ])),
                                        ])
                                    ])),
                            ])
                        ])),
                ]),
            ])
        ),
    ])
    let invalid = MongoError(
        domain: .server, rawDomain: 17, code: 121, message: "Document failed validation", reply: validation
    ).problem(host: "h")
    #expect(invalid.title == "The document doesn't pass the collection's validation")
    #expect(invalid.message == "“name”: type did not match ({ bsonType: \"string\" })")
    #expect(!invalid.message.contains("123"))  // the rejected value isn't repeated
    // `required` and `additionalProperties` name fields and give no reason (QA 2026-11-16 B6).
    let required: BSONDocument = [
        "errInfo": .document([
            "details": .document([
                "operatorName": "$jsonSchema",
                "schemaRulesNotSatisfied": .array(
                    BSONDocument(array: [
                        .document([
                            "operatorName": "required",
                            "specifiedAs": ["required": .array(BSONDocument(array: ["name", "email"]))],
                            "missingProperties": .array(BSONDocument(array: ["name", "email"])),
                        ]),
                        .document([
                            "operatorName": "additionalProperties",
                            "specifiedAs": ["additionalProperties": false],
                            "additionalProperties": .array(BSONDocument(array: ["x"])),
                        ]),
                    ])),
            ])
        ])
    ]
    let missing = MongoError(
        domain: .server, rawDomain: 17, code: 121, message: "Document failed validation", reply: required
    ).problem(host: "h")
    #expect(missing.message == "Missing required: “name” and “email”\nNot allowed here: “x”")
    // An older server says nothing more: its own message stays.
    let bare = MongoError(domain: .server, code: 121, message: "Document failed validation").problem(host: "h")
    #expect(bare.message == "Document failed validation")

    // QA F-M9-3: a unique index over duplicates showed raw, truncated server text.
    let build = MongoError(
        domain: .server, code: 11000,
        message:
            "Index build failed: 4b9c…: Collection qa.m9 ( 4b9c… ) :: caused by :: E11000 duplicate key error collection: qa.m9 index: status_1 dup key: { status: \"new\" }"
    ).problem(host: "h")
    #expect(build.title == "“status” has duplicate values")
    #expect(build.message.contains("status: \"new\""))
    let insert = MongoError(
        domain: .server, rawDomain: 17, code: 11000, message: "E11000 duplicate key error …",
        reply: try BSONDocument([("keyValue", .document(["email": "ann@example.com"])), ("code", 11000)])
    ).problem(host: "h")
    #expect(insert.title == "A document with this value already exists")
    #expect(insert.message == "Another document already has email: \"ann@example.com\".")

    // QA F-M5-6: a write to a view.
    let view = MongoError(domain: .server, code: 166, message: "Namespace qa.v is a view, not a collection")
        .problem(host: "h")
    #expect(view.title == "This is a view")
}

// QA F-M2-8: an option libmongoc doesn't know was accepted without a word.
@Test("connection string options read as libmongoc reads them, and a near miss names the option it resembles")
func uriOptions() {
    for name in URIOptions.documentedNames { #expect(URIOptions.isSupported(name), "\(name)") }
    #expect(URIOptions.isSupported("SSL") && URIOptions.isSupported("readpreferencetags"))
    #expect(!URIOptions.isSupported("retryWrite") && !URIOptions.isSupported("fooBarOption"))
    #expect(!URIOptions.isSupported("timeoutMS"))  // client-side operation timeouts: not in libmongoc
    #expect(URIOptions.suggestion(for: "retryWrite") == "retryWrites")
    #expect(URIOptions.suggestion(for: "replicaset") == "replicaSet")
    #expect(URIOptions.suggestion(for: "tlsCaFil") == "tlsCAFile")
    #expect(URIOptions.suggestion(for: "fooBarOption") == nil)
    #expect(URIOptions.suggestion(for: "x") == nil)  // one letter is two edits from "w": no guess
    #expect(URIOptions.editDistance(Array("kitten"), Array("sitting")) == 3)
    #expect(URIOptions.editDistance([], Array("ab")) == 2 && URIOptions.editDistance(Array("ab"), []) == 2)
}

// QA F-M18-2: the sidebar said "Connected" long after the server had stopped.
@Test(
    "libmongoc's monitors report a server that can't be reached, and the stream ends with the pool", .spec("CONN-06"),
    .timeLimit(.minutes(1)))
func reachabilityFollowsTheMonitors() async throws {
    let pool = try await MongoPool.open(
        uri: "mongodb://127.0.0.1:1/?serverSelectionTimeoutMS=600&directConnection=true")
    var updates = pool.reachability().makeAsyncIterator()
    #expect(await updates.next() == true)  // assumed until the monitors say otherwise
    _ = try? await pool.hello()  // starts the monitors, which find nothing there
    #expect(await updates.next() == false)
    await pool.close()
    #expect(await updates.next() == nil)
}

@Test("the reachability stream starts with the current answer and reports only changes")
func topologyWatcherStream() async {
    let watcher = TopologyWatcher()
    watcher.update(isReachable: false)
    var updates = watcher.updates().makeAsyncIterator()
    #expect(await updates.next() == false)
    watcher.update(isReachable: false)  // no change
    watcher.update(isReachable: true)
    #expect(await updates.next() == true)
    watcher.update(isReachable: false)
    watcher.finish()
    #expect(await updates.next() == false)
    #expect(await updates.next() == nil)
    watcher.update(isReachable: true)  // the pool is closing: nobody to tell
    var late = watcher.updates().makeAsyncIterator()
    #expect(await late.next() == nil)
}
