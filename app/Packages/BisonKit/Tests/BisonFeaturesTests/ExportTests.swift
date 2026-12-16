import BSONCore
import BisonDomain
import BisonDriver
import BisonTestSupport
import Foundation
import SuiteCore
import SuiteTestSupport
import Synchronization
import Testing

@testable import BisonFeatures

private let things = MongoNamespace(database: "io", collection: "things")

/// A fresh directory for one test; each test removes it when done.
private func makeDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("export-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func contents(of directory: URL) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
}

private func text(_ url: URL) throws -> String {
    try String(contentsOf: url, encoding: .utf8)
}

private func scripted(_ documents: [BSONDocument]) -> ScriptedDatabaseConnector {
    ScriptedDatabaseConnector(catalog: ["io": [CollectionInfo(name: "things")]], documents: [things: documents])
}

private func connect(_ connector: ScriptedDatabaseConnector) async throws -> any DatabaseClient {
    try await connector.connect(to: ConnectionProfile(name: "Test", uri: "mongodb://scripted"))
}

private func numbered(_ count: Int) -> [BSONDocument] {
    (0..<count).map { ["_id": .int32(Int32($0)), "n": .string("doc \($0)")] }
}

/// Documents whose values JSON can't hold without care: Int64 beyond 2^53, Decimal128, millisecond dates, ….
private func fidelityDocuments() throws -> [BSONDocument] {
    let id = try #require(ObjectId(hex: "65f1c0ffee0123456789abcd"))
    let price = try #require(Decimal128("1234567890.1234567890123456789"))
    return [
        [
            "_id": .objectId(id), "big": .int64(9_007_199_254_740_993), "small": .int64(5), "price": .decimal128(price),
            "at": .date(1_727_526_300_123), "ratio": .double(0.1), "whole": .double(3), "flag": true, "none": .null,
            "name": "Ada, \"the\" first\nline", "nested": ["a": .array(BSONDocument(array: [1, .int64(2)]))],
            "bin": .binary(BSONBinary(subtype: BSONBinary.uuid, data: Array(0..<16))),
        ],
        ["_id": 2, "big": .int64(-9_223_372_036_854_775_808), "price": .decimal128(try #require(Decimal128("-0.00")))],
    ]
}

private func makeJob(
    _ client: any DatabaseClient, _ options: ExportOptions, batchSize: Int = 1_000, temporaryDirectory: URL? = nil
) -> ExportJob {
    var job = ExportJob(client: client, namespace: things, options: options, batchSize: batchSize)
    job.temporaryDirectory = temporaryDirectory
    return job
}

nonisolated private final class ProgressLog: Sendable {
    private let entries = Mutex<[ExportProgress]>([])
    func append(_ progress: ExportProgress) { entries.withLock { $0.append(progress) } }
    var all: [ExportProgress] { entries.withLock { $0 } }
}

// MARK: - Formats

@Test("NDJSON in canonical EJSON parses back to byte-identical documents", .spec("IO-01"))
func ndjsonCanonicalRoundTrip() async throws {
    let directory = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let documents = try fidelityDocuments()
    let client = try await connect(scripted(documents))
    let destination = directory.appendingPathComponent("things.ndjson")

    let summary = try await makeJob(client, ExportOptions(format: .ndjson, ejsonMode: .canonical))
        .run(to: destination)

    let file = try text(destination)
    #expect(file.hasSuffix("}\n"))
    let lines = file.split(separator: "\n", omittingEmptySubsequences: false).dropLast()
    #expect(lines.count == documents.count)
    for (line, original) in zip(lines, documents) {
        #expect(try EJSONText.document(from: String(line)).bytes == original.bytes)
    }
    #expect(file.contains("\"$numberLong\" : \"9007199254740993\""))
    #expect(summary.documents == 2)
    #expect(summary.format == .ndjson)
    #expect(summary.bytes == Int64(file.utf8.count))
    #expect(summary.destination == destination)
    #expect(contents(of: directory) == ["things.ndjson"])
}

@Test("relaxed EJSON keeps Int64 beyond 2^53, Decimal128 and millisecond dates exact", .spec("IO-01"))
func ndjsonRelaxedExactness() async throws {
    let directory = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let documents = try fidelityDocuments()
    let client = try await connect(scripted(documents))
    let destination = directory.appendingPathComponent("things.ndjson")

    _ = try await makeJob(client, ExportOptions(format: .ndjson, ejsonMode: .relaxed)).run(to: destination)

    let lines = try text(destination).split(separator: "\n")
    let first = try EJSONText.document(from: String(lines[0]))
    #expect(lines[0].contains("\"big\" : 9007199254740993"))
    #expect(first["big"] == .int64(9_007_199_254_740_993))
    #expect(first["price"] == documents[0]["price"])
    #expect(first["at"] == .date(1_727_526_300_123))
    #expect(first["ratio"] == .double(0.1))
    #expect(first["name"] == documents[0]["name"])
    let second = try EJSONText.document(from: String(lines[1]))
    #expect(second["big"] == .int64(.min))
    #expect(second["price"] == documents[1]["price"])
}

@Test("a JSON array is '[\\n' + documents joined by ',\\n' + '\\n]'; an empty one is '[]'", .spec("IO-01"))
func jsonArrayLayout() async throws {
    let directory = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let documents = try fidelityDocuments()
    let destination = directory.appendingPathComponent("things.json")

    // Batches of one make sure separators are right across batch boundaries.
    _ = try await makeJob(
        try await connect(scripted(documents)), ExportOptions(format: .jsonArray, ejsonMode: .canonical), batchSize: 1
    )
    .run(to: destination)

    let expected =
        "[\n" + documents.map { EJSONText.string($0, canonical: true) }.joined(separator: ",\n") + "\n]"
    #expect(try text(destination) == expected)

    let empty = directory.appendingPathComponent("empty.json")
    let summary = try await makeJob(try await connect(scripted([])), ExportOptions()).run(to: empty)
    #expect(try text(empty) == "[]")
    #expect(summary.documents == 0)
}

@Test("CSV exports the chosen columns with a header, exact scalars and JSON for arrays", .spec("IO-01"))
func csvExport() async throws {
    let directory = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let documents = try fidelityDocuments()
    let destination = directory.appendingPathComponent("things.csv")
    let options = ExportOptions(
        format: .csv, csvColumns: ["_id", "big", "price", "at", "name", "nested.a", "bin", "none", "missing"])

    _ = try await makeJob(try await connect(scripted(documents)), options, batchSize: 1).run(to: destination)

    #expect(
        try text(destination)
            == "_id,big,price,at,name,nested.a,bin,none,missing\r\n"
            + "65f1c0ffee0123456789abcd,9007199254740993,1234567890.1234567890123456789,2024-09-28T12:25:00.123Z,"
            + "\"Ada, \"\"the\"\" first\nline\",\"[ 1, 2 ]\",AAECAwQFBgcICQoLDA0ODw==,,\r\n"
            + "2,-9223372036854775808,-0.00,,,,,,\r\n")

    var noHeader = options
    noHeader.csvIncludesHeader = false
    noHeader.csvColumns = ["_id"]
    let bare = directory.appendingPathComponent("bare.csv")
    _ = try await makeJob(try await connect(scripted(documents)), noHeader).run(to: bare)
    #expect(try text(bare) == "65f1c0ffee0123456789abcd\r\n2\r\n")
}

@Test("the current query's filter, sort, skip and limit decide what is exported", .spec("IO-01"))
func querySource() async throws {
    let directory = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let connector = scripted(numbered(10))
    let destination = directory.appendingPathComponent("q.csv")
    let query = FindQuery(filter: ["_id": ["$gte": 2]], sort: ["_id": -1], skip: 1, limit: 3)
    let options = ExportOptions(source: .query(query), format: .csv, csvColumns: ["_id"], csvIncludesHeader: false)

    _ = try await makeJob(try await connect(connector), options, batchSize: 2).run(to: destination)

    #expect(try text(destination) == "8\r\n7\r\n6\r\n")
    #expect(connector.calls.streams.map(\.target) == [.find(query)])
    #expect(connector.calls.streams.map(\.batchSize) == [2])
}

@Test("an aggregation pipeline's results are exported; pipelines that write are refused", .spec("IO-01"))
func pipelineSource() async throws {
    let directory = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let client = try await connect(scripted(numbered(5)))
    let destination = directory.appendingPathComponent("p.ndjson")
    let pipeline: [BSONDocument] = [["$match": ["_id": ["$lt": 2]]]]

    _ = try await makeJob(client, ExportOptions(source: .pipeline(pipeline), format: .ndjson)).run(to: destination)
    #expect(try text(destination).split(separator: "\n").count == 2)

    let writing: [BSONDocument] = [["$out": "copy"]]
    let refused = await #expect(throws: Problem.self) {
        _ = try await makeJob(client, ExportOptions(source: .pipeline(writing))).run(to: destination)
    }
    #expect(refused?.title == "This pipeline writes data")
}

@Test("a CSV export with no columns is refused before touching the disk", .spec("IO-01"))
func csvNeedsColumns() async throws {
    let directory = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let destination = directory.appendingPathComponent("x.csv")
    let problem = await #expect(throws: Problem.self) {
        _ = try await makeJob(try await connect(scripted(numbered(1))), ExportOptions(format: .csv))
            .run(to: destination)
    }
    #expect(problem?.title == "No columns selected")
    #expect(contents(of: directory).isEmpty)
}

@Test("large exports are flushed to disk in chunks and still come out whole", .spec("IO-01"))
func largeExport() async throws {
    let directory = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let blob = String(repeating: "x", count: 10_000)
    let documents: [BSONDocument] = (0..<300).map { ["_id": .int32(Int32($0)), "blob": .string(blob)] }
    let destination = directory.appendingPathComponent("big.ndjson")

    let summary = try await makeJob(try await connect(scripted(documents)), ExportOptions(format: .ndjson))
        .run(to: destination)

    #expect(summary.bytes > Int64(ExportFileWriter.bufferSize * 2))
    let attributes = try FileManager.default.attributesOfItem(atPath: destination.path)
    #expect((attributes[.size] as? NSNumber)?.int64Value == summary.bytes)
    #expect(try text(destination).split(separator: "\n").count == 300)
}

// MARK: - Progress, totals, destination handling

@Test("progress is reported after every batch with the known total, bytes and rate", .spec("IO-01"))
func progressReports() async throws {
    let directory = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let clock = TestClock()
    let log = ProgressLog()
    var job = makeJob(try await connect(scripted(numbered(5))), ExportOptions(format: .ndjson), batchSize: 2)
    job.clock = clock

    let summary = try await job.run(to: directory.appendingPathComponent("p.ndjson")) { progress in
        log.append(progress)
        clock.advance(by: .seconds(1))
    }

    #expect(log.all.map(\.documentsWritten) == [0, 2, 4, 5])
    #expect(log.all.allSatisfy { $0.totalDocuments == 5 })
    #expect(log.all.map(\.elapsed) == [.zero, .seconds(1), .seconds(2), .seconds(3)])
    #expect(log.all.map(\.bytesWritten) == log.all.map(\.bytesWritten).sorted())
    #expect(log.all.last?.bytesWritten == summary.bytes)
    #expect(log.all.last?.fractionCompleted == 1)
    #expect(log.all[1].fractionCompleted == 0.4)
    #expect(log.all[2].documentsPerSecond == 2)
    #expect(log.all[0].documentsPerSecond == nil)
    #expect(summary.duration == .seconds(4))
}

@Test("totals: metadata count for collections, skip/limit applied, a quick exact count for filters, none for pipelines")
func totals() async throws {
    let connector = scripted(numbered(10))
    let client = try await connect(connector)
    func total(_ source: ExportSource) async -> Int64? {
        await ExportJob.cheapTotal(of: source, client: client, namespace: things)
    }
    #expect(await total(.collection) == 10)
    #expect(await total(.query(FindQuery(skip: 3, limit: 0))) == 7)
    #expect(await total(.query(FindQuery(skip: 3, limit: 4))) == 4)
    #expect(await total(.query(FindQuery(skip: 30, limit: 4))) == 0)
    #expect(await total(.query(FindQuery(filter: ["_id": ["$lt": 4]], limit: 0))) == 4)
    #expect(connector.calls.counts == [["_id": ["$lt": 4]]])
    #expect(await total(.pipeline([])) == nil)
    connector.failCount(with: Problem(title: "t", message: "m"))
    #expect(await total(.query(FindQuery(filter: ["a": 1]))) == nil)
    #expect(ExportSource.collection.hasInstantTotal)
    #expect(ExportSource.pipeline([]).hasInstantTotal)
    #expect(ExportSource.query(FindQuery()).hasInstantTotal)
    #expect(!ExportSource.query(FindQuery(filter: ["a": 1])).hasInstantTotal)
}

@Test("a filtered export's total counts under the query's collation", .spec("IO-01"))
func totalUsesCollation() async throws {
    let connector = scripted(numbered(3))
    let client = try await connect(connector)
    let caseInsensitive: BSONDocument = ["locale": "en", "strength": 2]
    let query = FindQuery(filter: ["n": "DOC 1"], collation: caseInsensitive, limit: 0)
    _ = await ExportJob.cheapTotal(of: .query(query), client: client, namespace: things)
    #expect(connector.calls.countCollations == [caseInsensitive])
    _ = await ExportJob.cheapTotal(
        of: .query(FindQuery(filter: ["n": "doc 1"], limit: 0)), client: client, namespace: things)
    #expect(connector.calls.countCollations == [caseInsensitive, nil])
}

@Test("a slow count never delays the export: the total just stays unknown", .spec("IO-01"))
func slowCountDoesNotBlock() async throws {
    let directory = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let connector = scripted(numbered(3))
    connector.holdNextCount()
    let log = ProgressLog()
    let options = ExportOptions(source: .query(FindQuery(filter: ["_id": ["$gte": 0]], limit: 0)), format: .ndjson)

    let summary = try await makeJob(try await connect(connector), options).run(
        to: directory.appendingPathComponent("s.ndjson")
    ) { log.append($0) }

    #expect(summary.documents == 3)
    #expect(log.all.last?.documentsWritten == 3)
    connector.releaseCount()
}

@Test("an existing destination is replaced only by a complete export", .spec("IO-01"))
func overwrite() async throws {
    let directory = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let destination = directory.appendingPathComponent("things.ndjson")
    try Data("old contents".utf8).write(to: destination)
    let connector = scripted(numbered(4))

    connector.failStream(afterBatches: 1, with: Problem(title: "Lost connection", message: "m"))
    await #expect(throws: Problem.self) {
        _ = try await makeJob(try await connect(connector), ExportOptions(format: .ndjson), batchSize: 2)
            .run(to: destination)
    }
    #expect(try text(destination) == "old contents")
    #expect(contents(of: directory) == ["things.ndjson"])

    connector.failStream(with: nil)
    _ = try await makeJob(try await connect(connector), ExportOptions(format: .ndjson)).run(to: destination)
    #expect(try text(destination).split(separator: "\n").count == 4)
    #expect(contents(of: directory) == ["things.ndjson"])
}

@Test("a missing destination folder fails with a clear problem and leaves nothing behind", .spec("IO-01"))
func missingFolder() async throws {
    let directory = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let destination = directory.appendingPathComponent("gone/things.json")
    let client = try await connect(scripted(numbered(2)))

    let problem = await #expect(throws: Problem.self) {
        _ = try await makeJob(client, ExportOptions()).run(to: destination)
    }
    #expect(problem?.title == "Can't save “things.json”")
    #expect(problem?.recoverySuggestion != nil)

    // With the temporary file forced into a folder that doesn't exist, opening fails up front.
    let missing = directory.appendingPathComponent("nope")
    await #expect(throws: Problem.self) {
        _ = try await makeJob(client, ExportOptions(), temporaryDirectory: missing)
            .run(to: directory.appendingPathComponent("x.json"))
    }
    #expect(contents(of: directory).isEmpty)
}

@Test("the writer deletes its temporary file when committing fails, and aborting twice is harmless")
func writerCommitFailure() async throws {
    let directory = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let temporary = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: temporary) }
    let destination = directory.appendingPathComponent("w.json")
    let writer = ExportFileWriter(destination: destination, options: ExportOptions(), temporaryDirectory: temporary)
    try await writer.open()
    try await writer.write(numbered(2))
    let url = try #require(await writer.temporaryURL)
    try FileManager.default.removeItem(at: url)  // e.g. a cleanup tool removed it

    await #expect(throws: Problem.self) { _ = try await writer.commit() }
    #expect(!FileManager.default.fileExists(atPath: destination.path))
    await writer.abort()
    await writer.abort()
    #expect(contents(of: temporary).isEmpty)
    #expect(await writer.temporaryURL == nil)

    let unopened = ExportFileWriter(destination: destination, options: ExportOptions(), temporaryDirectory: temporary)
    await #expect(throws: Problem.self) { _ = try await unopened.commit() }
}

// MARK: - Model

private func makeModel(
    _ connector: ScriptedDatabaseConnector, options: ExportOptions = ExportOptions(format: .ndjson),
    batchSize: Int = 2, temporaryDirectory: URL
) async throws -> ExportModel {
    let model = ExportModel(
        client: try await connect(connector), namespace: things, options: options, batchSize: batchSize,
        clock: TestClock())
    model.temporaryDirectory = temporaryDirectory
    return model
}

@Test("the model runs an export: running with progress, then finished with a summary", .spec("IO-01"))
func modelFinishes() async throws {
    let directory = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let temporary = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: temporary) }
    let connector = scripted(numbered(5))
    connector.holdNextStream(afterBatches: 1)
    let model = try await makeModel(connector, temporaryDirectory: temporary)
    let destination = directory.appendingPathComponent(model.suggestedFileName)
    #expect(model.suggestedFileName == "things.ndjson")
    #expect(model.canStart)
    #expect(model.options.ejsonMode == .canonical)  // exact types by default
    model.options.ejsonMode = .relaxed  // the byte counts below are for relaxed output

    model.start(to: destination)
    #expect(model.state.isRunning)
    #expect(!model.canStart)
    try await waitWhile { !connector.isHoldingStream }
    #expect(model.state == .running(ExportProgress(documentsWritten: 2, totalDocuments: 5, bytesWritten: 58)))
    #expect(contents(of: temporary).count == 1)
    model.start(to: directory.appendingPathComponent("second.ndjson"))  // ignored while running
    connector.releaseStream()
    await model.waitUntilFinished()

    guard case .finished(let summary) = model.state else {
        Issue.record("expected finished, got \(model.state)")
        return
    }
    #expect(summary.documents == 5)
    #expect(contents(of: directory) == ["things.ndjson"])
    #expect(contents(of: temporary).isEmpty)
    #expect(connector.calls.streams.count == 1)
    #expect(!model.state.isRunning)
}

@Test("cancelling mid-stream stops the cursor, deletes the partial file and ends as cancelled", .spec("IO-01"))
func modelCancel() async throws {
    let directory = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let temporary = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: temporary) }
    let connector = scripted(numbered(10))
    connector.holdNextStream(afterBatches: 2)
    let model = try await makeModel(connector, temporaryDirectory: temporary)
    let destination = directory.appendingPathComponent("things.ndjson")

    model.start(to: destination)
    try await waitWhile { !connector.isHoldingStream }
    #expect(contents(of: temporary).count == 1)
    model.cancel()
    await model.waitUntilFinished()

    #expect(model.state == .cancelled)
    #expect(!FileManager.default.fileExists(atPath: destination.path))
    #expect(contents(of: temporary).isEmpty)
    #expect(contents(of: directory).isEmpty)
}

@Test("a database error mid-stream fails the export with that problem and leaves no partial file", .spec("IO-01"))
func modelFailure() async throws {
    let directory = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let temporary = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: temporary) }
    let connector = scripted(numbered(10))
    let lost = Problem(title: "Lost connection to the server", message: "The network went away.")
    connector.failStream(afterBatches: 2, with: lost)
    let model = try await makeModel(connector, temporaryDirectory: temporary)

    model.start(to: directory.appendingPathComponent("things.ndjson"))
    await model.waitUntilFinished()

    #expect(model.state == .failed(lost))
    #expect(contents(of: directory).isEmpty)
    #expect(contents(of: temporary).isEmpty)

    // Other errors become a generic problem that keeps the raw text in details.
    connector.failStream(with: CocoaError(.fileReadUnknown))
    model.start(to: directory.appendingPathComponent("things.ndjson"))
    await model.waitUntilFinished()
    #expect(model.state.isRunning == false)
    if case .failed(let problem) = model.state {
        #expect(problem.details != nil)
    } else {
        Issue.record("expected failed, got \(model.state)")
    }
}

@Test("columns are discovered from a sample of the source and all selected by default", .spec("IO-01"))
func modelColumns() async throws {
    let temporary = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: temporary) }
    let documents: [BSONDocument] = [
        ["name": "a", "_id": 1, "address": ["city": "x"]], ["_id": 2, "tags": .array(BSONDocument(array: [1]))],
    ]
    let connector = scripted(documents)
    let model = try await makeModel(connector, options: ExportOptions(format: .csv), temporaryDirectory: temporary)
    #expect(!model.canStart)

    await model.loadColumns(sampleSize: 50)
    #expect(model.availableColumns == .loaded(["_id", "name", "address.city", "tags"]))
    #expect(model.options.csvColumns == ["_id", "name", "address.city", "tags"])
    #expect(connector.calls.samples == [.init(size: 50, namespace: things)])
    #expect(model.canStart)

    // The column picker: turning columns off and on keeps the discovered order.
    model.setColumn("name", included: false)
    model.setColumn("_id", included: false)
    #expect(model.options.csvColumns == ["address.city", "tags"])
    model.setColumn("_id", included: true)
    model.setColumn("name", included: true)
    #expect(model.options.csvColumns == ["_id", "name", "address.city", "tags"])
    model.setColumn("extra", included: true)  // not in the sample: appended
    #expect(model.options.csvColumns.last == "extra")
    model.setColumn("extra", included: false)

    // Select All / Deselect All: every discovered column, or none (then CSV can't start).
    model.setAllColumns(included: false)
    #expect(model.options.csvColumns.isEmpty && !model.canStart)
    model.setAllColumns(included: true)
    #expect(model.options.csvColumns == ["_id", "name", "address.city", "tags"] && model.canStart)

    // A chosen selection is kept when the list reloads.
    model.options.csvColumns = ["name"]
    model.options.source = .query(FindQuery(filter: ["_id": 2], limit: 0))
    await model.loadColumns(sampleSize: 50)
    #expect(model.availableColumns == .loaded(["_id", "tags"]))
    #expect(model.options.csvColumns == ["name"])
    #expect(connector.calls.finds.last?.limit == 50)

    model.options.source = .query(FindQuery(limit: 1))
    await model.loadColumns(sampleSize: 50)
    #expect(connector.calls.finds.last?.limit == 1)

    model.options.source = .pipeline([["$match": ["_id": 1]]])
    await model.loadColumns()
    #expect(model.availableColumns == .loaded(["_id", "name", "address.city"]))
    #expect(connector.calls.aggregates.count == 1)

    model.options.source = .pipeline([["$merge": "elsewhere"]])
    await model.loadColumns()
    #expect(model.availableColumns == .loaded([]))
    #expect(connector.calls.aggregates.count == 1)

    model.options.source = .collection
    connector.failSample(with: Problem(title: "Sampling failed", message: "m"))
    await model.loadColumns()
    #expect(model.availableColumns.problem?.title == "Sampling failed")
}

@Test("formats, modes and progress values describe themselves")
func descriptions() {
    #expect(ExportFormat.allCases.map(\.fileExtension) == ["json", "ndjson", "csv"])
    #expect(ExportFormat.allCases.allSatisfy { !$0.title.isEmpty })
    #expect(ExportEJSONMode.allCases.allSatisfy { !$0.title.isEmpty })
    #expect(ExportProgress(documentsWritten: 5, totalDocuments: 0).fractionCompleted == nil)
    #expect(ExportProgress(documentsWritten: 7, totalDocuments: 5).fractionCompleted == 1)
    #expect(ExportProgress(documentsWritten: 3, elapsed: .milliseconds(1500)).documentsPerSecond == 2)
    #expect(!ExportState.idle.isRunning)
    #expect(ExportSource.collection.target == .find(FindQuery(limit: 0)))
    #expect(ExportSource.pipeline([], allowDiskUse: true).target == .aggregate([], allowDiskUse: true))
}
