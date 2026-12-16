import BSONCore
import BisonDomain
import BisonDriver
import Foundation
import SuiteCore
import Synchronization
import Testing

@testable import BisonScript

// QA corpus for Query Builder scripts (QRY-10), run against the manual-QA server (`qa-env.sh up`, seed.js):
//   BISON_QA_MONGODB_URI=mongodb://… swift test --filter ScriptQACorpus
// Skipped when the variable isn't set. Every expectation comes from the seed data, not from Bison.

/// What one script produced.
struct QARun: Sendable {
    var output: [String]
    var info: [String]
    var warnings: [String]
    var errors: [String]
    var result: ScriptResult?
    var error: ScriptError?
    var confirmed: [DatabaseOperation]

    var text: String { output.joined(separator: "\n") }
}

struct QACase: Sendable {
    let name: String
    let script: String
    /// Returns a list of failures (empty = pass).
    let check: @Sendable (QARun) -> [String]
    var refuseWrites = false
    var database = "qa_shop"
}

/// Checks that read like the assertions they are.
enum Q {
    static func output(_ expected: [String]) -> @Sendable (QARun) -> [String] {
        { run in
            var failures = noError(run)
            if run.output != expected { failures.append("output \(run.output) ≠ \(expected)") }
            return failures
        }
    }

    static func noError(_ run: QARun) -> [String] {
        run.error.map { ["unexpected error: \($0.description)"] } ?? []
    }

    static func error(containing needle: String, line: Int? = nil) -> @Sendable (QARun) -> [String] {
        { run in
            guard let error = run.error else { return ["expected an error containing “\(needle)”, got none"] }
            var failures: [String] = []
            if !error.message.localizedCaseInsensitiveContains(needle) {
                failures.append("error “\(error.message)” lacks “\(needle)”")
            }
            if let line, error.line != line {
                failures.append("error line \(String(describing: error.line)) ≠ \(line)")
            }
            return failures
        }
    }

    static func value(_ expected: BSONValue) -> @Sendable (QARun) -> [String] {
        { run in
            var failures = noError(run)
            if run.result != .value(expected) {
                failures.append("result \(String(describing: run.result)) ≠ value \(expected)")
            }
            return failures
        }
    }

    static func all(_ checks: (@Sendable (QARun) -> [String])...) -> @Sendable (QARun) -> [String] {
        { run in checks.flatMap { $0(run) } }
    }

    static func custom(_ body: @escaping @Sendable (QARun) -> [String]) -> @Sendable (QARun) -> [String] {
        { run in noError(run) + body(run) }
    }
}

enum QAEnvironment {
    static var uri: String? { ProcessInfo.processInfo.environment["BISON_QA_MONGODB_URI"] }
}

@Suite(.enabled(if: QAEnvironment.uri != nil), .serialized)
struct ScriptQACorpus {
    @Test("QA corpus: every case against the seeded server")
    func corpus() async throws {
        let uri = try #require(QAEnvironment.uri)
        let client = try await LiveDatabaseConnector().connect(to: ConnectionProfile(name: "QA", uri: uri))
        defer { Task { await client.close() } }
        // A scratch database for writes, dropped before and after.
        _ = try? await client.aggregate(
            [], in: MongoNamespace(database: "qa_scratch", collection: "x"), options: .init())

        var report: [String] = []
        var passed = 0
        for qaCase in QACases.all {
            let run = await Self.run(qaCase, client: client)
            let failures = qaCase.check(run)
            if failures.isEmpty {
                passed += 1
            } else {
                report.append(
                    "✘ \(qaCase.name)\n    " + failures.joined(separator: "\n    ")
                        + "\n    output: \(run.output.prefix(6))")
            }
        }
        let summary = "QA corpus: \(passed)/\(QACases.all.count) passed"
        print(summary)
        report.forEach { print($0) }
        #expect(report.isEmpty, "\(summary)\n\(report.joined(separator: "\n"))")
    }

    static func run(_ qaCase: QACase, client: any DatabaseClient) async -> QARun {
        let lines = Mutex<[(ConsoleEntry.Kind, String)]>([])
        let confirmed = Mutex<[DatabaseOperation]>([])
        let environment = ScriptEnvironment(
            client: client, database: qaCase.database, maxTimeMS: 60_000,
            confirm: { operation, _ in
                if qaCase.refuseWrites { throw ScriptError(message: "Refused by QA") }
                confirmed.withLock { $0.append(operation) }
            },
            log: { kind, text in lines.withLock { $0.append((kind, text)) } })
        var run = QARun(output: [], info: [], warnings: [], errors: [], result: nil, error: nil, confirmed: [])
        do {
            run.result = try await ScriptEngine.run(qaCase.script, environment: environment)
        } catch let error as ScriptError {
            run.error = error
        } catch {
            run.error = ScriptError(message: "non-script error: \(error)")
        }
        let all = lines.withLock { $0 }
        run.output = all.filter { $0.0 == .output }.map(\.1)
        run.info = all.filter { $0.0 == .info }.map(\.1)
        run.warnings = all.filter { $0.0 == .warning }.map(\.1)
        run.errors = all.filter { $0.0 == .error }.map(\.1)
        run.confirmed = confirmed.withLock { $0 }
        return run
    }
}
