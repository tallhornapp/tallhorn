import BSONCore
import BisonDomain
import BisonDriver
import Darwin
import Foundation
import MongoCore
import MongoTestSupport
import SuiteCore
import SuiteTestSupport
import Synchronization
import Testing

@testable import BisonFeatures

/// The process's physical footprint (what Activity Monitor shows as Memory).
nonisolated private func footprint() -> Int64 {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return result == KERN_SUCCESS ? Int64(info.phys_footprint) : 0
}

nonisolated private final class BatchCounter: Sendable {
    private let state = Mutex<(reports: Int, peak: Int64)>((0, 0))
    func record() { state.withLock { $0 = ($0.reports + 1, max($0.peak, footprint())) } }
    var reports: Int { state.withLock { $0.reports } }
    var peak: Int64 { state.withLock { $0.peak } }
}

@Suite(.integrationOnly, .serialized)
struct ExportIntegrationTests {
    @Test(
        "100k documents stream from a real server to NDJSON and CSV in batches, exactly and in bounded memory",
        .spec("IO-01"), .tags(.integration))
    func exportManyDocuments() async throws {
        let cluster = try await TestCluster.shared()
        let client = try await LiveDatabaseConnector().connect(to: ConnectionProfile(name: "Test", uri: cluster.uri))
        let database = TestCluster.uniqueDatabaseName()
        let namespace = MongoNamespace(database: database, collection: "many")
        let setup = try await MongoPool.open(uri: cluster.uri)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("export-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let total = 100_000
        for start in stride(from: 0, to: total, by: 10_000) {
            let batch: [BSONDocument] = (start..<start + 10_000).map { index in
                [
                    "_id": .int32(Int32(index)), "big": .int64(9_007_199_254_740_993 + Int64(index)),
                    "name": .string("n\(index)"),
                ]
            }
            _ = try await client.insert(batch, into: namespace)
        }

        // NDJSON, canonical: every line parses back to the exact document.
        let ndjson = directory.appendingPathComponent("many.ndjson")
        let counter = BatchCounter()
        let before = footprint()
        let summary = try await ExportJob(
            client: client, namespace: namespace,
            options: ExportOptions(
                source: .query(FindQuery(sort: ["_id": 1], limit: 0)), format: .ndjson,
                ejsonMode: .canonical)
        )
        .run(to: ndjson) { progress in
            #expect(progress.totalDocuments == Int64(total))
            counter.record()
        }
        #expect(summary.documents == total)
        #expect(counter.reports == total / 1_000 + 1)  // the initial report, then one per batch
        #expect(counter.peak - before < 256 << 20)

        let lines = try String(contentsOf: ndjson, encoding: .utf8).split(separator: "\n")
        #expect(lines.count == total)
        let last = try EJSONText.document(from: String(lines[total - 1]))
        #expect(last["_id"] == .int32(Int32(total - 1)))
        #expect(last["big"] == .int64(9_007_199_254_740_993 + Int64(total - 1)))

        // CSV of the whole collection through the model.
        let csv = directory.appendingPathComponent("many.csv")
        let model = ExportModel(
            client: client, namespace: namespace, options: ExportOptions(source: .collection, format: .csv))
        await model.loadColumns()
        #expect(model.options.csvColumns == ["_id", "big", "name"])
        model.start(to: csv)
        await model.waitUntilFinished()
        guard case .finished(let csvSummary) = model.state else {
            Issue.record("expected finished, got \(model.state)")
            return
        }
        #expect(csvSummary.documents == total)
        let rows = try String(contentsOf: csv, encoding: .utf8).split(separator: "\r\n")
        #expect(rows.count == total + 1)
        #expect(Set(rows.dropFirst()).contains("0,9007199254740993,n0"))

        _ = try await setup.command(["dropDatabase": 1], database: database)
        await client.close()
    }
}
