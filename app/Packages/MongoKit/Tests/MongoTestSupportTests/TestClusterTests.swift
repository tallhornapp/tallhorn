import Foundation
import Network
import SuiteTestSupport
import Testing

@testable import MongoTestSupport

@Test("cluster ids encode topology and version")
func clusterIDs() {
    #expect(TestCluster.clusterID(topology: .replicaSet, version: "8.0") == "bison-test-replset-8_0")
    #expect(TestCluster.clusterID(topology: .standalone, version: "4.4") == "bison-test-standalone-4_4")
}

@Test("the runner list is parsed by exact id")
func runnerListParsing() {
    let output = """
        bison-test-replset-8_0: mongodb://127.0.0.1:1,127.0.0.1:2/?replicaSet=rs
        bison-test-replset-8_0-other: mongodb://127.0.0.1:9
        """
    #expect(
        TestCluster.uri(forID: "bison-test-replset-8_0", inRunnerList: output)
            == "mongodb://127.0.0.1:1,127.0.0.1:2/?replicaSet=rs")
    #expect(TestCluster.uri(forID: "missing", inRunnerList: output) == nil)
}

@Test("hosts are extracted from seed-list URIs, with the default port and credentials skipped")
func hostParsing() {
    let hosts = TestCluster.hosts(inURI: "mongodb://u:p@a.example:27018,b.example/db?tls=true")
    #expect(hosts.map(\.host) == ["a.example", "b.example"])
    #expect(hosts.map(\.port) == [27018, 27017])
    #expect(TestCluster.hosts(inURI: "not a uri").isEmpty)
    #expect(TestCluster.hosts(inURI: "mongodb://h:notaport").isEmpty)
}

@Test("unique database names don't collide")
func uniqueNames() {
    let names = Set((0..<100).map { _ in TestCluster.uniqueDatabaseName() })
    #expect(names.count == 100)
    #expect(names.allSatisfy { $0.hasPrefix("test_") && $0.count <= 25 })
}

@Test("an explicit URI in the environment is used without starting anything")
func externalURI() async throws {
    let cluster = try await TestCluster.shared(.sharded, environment: ["BISON_TEST_MONGODB_URI": "mongodb://x:1"])
    #expect(cluster.uri == "mongodb://x:1")
    #expect(cluster.topology == .sharded)
    let again = try await TestCluster.shared(.sharded, environment: [:])
    #expect(again === cluster)
}

@Test("the server version comes from the environment, 8.0 when unset or empty")
func serverVersion() {
    #expect(TestCluster.version(in: [:]) == "8.0")
    #expect(TestCluster.version(in: ["BISON_TEST_MONGODB_VERSION": ""]) == "8.0")
    #expect(TestCluster.version(in: ["BISON_TEST_MONGODB_VERSION": "7.0"]) == "7.0")
}

@Test("concurrent first requests for a topology share one start")
func oneStartPerTopology() async throws {
    let starts = StartGate()
    let registry = TestCluster.Registry { topology, _ in
        await starts.enter()
        await starts.waitUntilOpen()
        return "mongodb://\(topology.rawValue)"
    }
    let first = await registry.startingCluster(topology: .replicaSet, environment: [:])
    let second = await registry.startingCluster(topology: .replicaSet, environment: [:])
    let other = await registry.startingCluster(topology: .standalone, environment: [:])
    #expect(first == second)
    #expect(first != other)
    async let a = registry.cluster(topology: .replicaSet, environment: [:])
    async let b = registry.cluster(topology: .replicaSet, environment: [:])
    await starts.open()
    let (x, y) = try await (a, b)
    #expect(x === y)
    #expect(x.uri == "mongodb://replset")
    #expect(try await other.value.uri == "mongodb://standalone")
    #expect(await starts.entered == 2)
}

@Test("a failed start isn't kept: the next request starts again")
func failedStartIsRetried() async throws {
    let starts = StartGate()
    let registry = TestCluster.Registry { _, _ in
        await starts.enter()
        if await starts.entered == 1 { throw MongoRunner.Failure.uriNotReported("x") }
        return "mongodb://ok"
    }
    await #expect(throws: MongoRunner.Failure.self) {
        _ = try await registry.cluster(topology: .standalone, environment: [:])
    }
    #expect(try await registry.cluster(topology: .standalone, environment: [:]).uri == "mongodb://ok")
    #expect(await starts.entered == 2)
}

/// Counts starts and holds them until opened.
private actor StartGate {
    private(set) var entered = 0
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func enter() { entered += 1 }

    func waitUntilOpen() async {
        if isOpen { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func open() {
        isOpen = true
        waiting.forEach { $0.resume() }
        waiting.removeAll()
    }
}

@Test("executables are located on PATH or the standard directories")
func locateExecutables() {
    #expect(MongoRunner.locate("true", path: nil)?.path == "/usr/bin/true")
    #expect(MongoRunner.locate("mkdir", path: nil)?.path == "/bin/mkdir")
    #expect(MongoRunner.locate("definitely-not-a-tool-\(UUID())", path: "/tmp") == nil)
}

@Test("servers start through the repository's pinned mongodb-runner, never an npx download")
func pinnedRunner() {
    #expect(MongoRunner.script.lastPathComponent == "mongodb-runner.sh")
    #expect(FileManager.default.isExecutableFile(atPath: MongoRunner.script.path))
    let pins = MongoRunner.script.deletingLastPathComponent().appendingPathComponent("mongodb-runner")
    #expect(FileManager.default.fileExists(atPath: pins.appendingPathComponent("package-lock.json").path))
}

@Test("a missing Node.js is reported clearly")
func missingNode() async {
    let runner = MongoRunner(environment: ["PATH": "/nonexistent"])
    // Only meaningful where Node.js isn't installed in the standard directories.
    if MongoRunner.locate("node", path: "/nonexistent") == nil {
        await #expect(throws: MongoRunner.Failure.self) {
            _ = try await runner.ensureRunning(id: "x", topology: .standalone, version: "8.0")
        }
    }
    #expect(MongoRunner.Failure.nodeNotFound.description.contains("BISON_TEST_MONGODB_URI"))
    #expect(MongoRunner.Failure.uriNotReported("id").description.contains("id"))
    #expect(MongoRunner.Failure.commandFailed("ls", status: 2, output: "boom").description.contains("boom"))
}

@Test("a failing command surfaces its status and output")
func failingCommand() async throws {
    let (status, output) = try await MongoRunner.run(
        URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "echo nope; exit 3"], environment: [:])
    #expect(status == 3)
    #expect(output.contains("nope"))
}

@Test("output larger than a pipe holds is read while the command runs", .timeLimit(.minutes(1)))
func largeOutputIsDrained() async throws {
    // A pipe buffers 64 KB: unread, the child blocks writing and never exits.
    let (status, output) = try await MongoRunner.run(
        URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "head -c 300000 /dev/zero | tr '\\0' x; echo; echo done"],
        environment: ["PATH": "/usr/bin:/bin"])
    #expect(status == 0)
    #expect(output.utf8.count == 300_000 + "\ndone\n".utf8.count)
    #expect(output.hasSuffix("done\n"))
}

@Test("a command that can't start is reported, and nothing waits for its output")
func commandThatCannotStart() async {
    await #expect(throws: (any Error).self) {
        _ = try await MongoRunner.run(
            URL(fileURLWithPath: "/nonexistent-\(UUID())"), arguments: [], environment: [:])
    }
}

@Test(
    "the shared replica set starts (or is reused) and accepts TCP connections", .tags(.integration, .slow),
    .integrationOnly)
func sharedClusterIsReachable() async throws {
    let cluster = try await TestCluster.shared(.replicaSet)
    let first = try #require(TestCluster.hosts(inURI: cluster.uri).first)
    let reachable = await canConnect(host: first.host, port: first.port)
    #expect(reachable, "\(cluster.uri)")
}

private func canConnect(host: String, port: Int) async -> Bool {
    await withCheckedContinuation { continuation in
        let connection = NWConnection(
            host: NWEndpoint.Host(host), port: NWEndpoint.Port(integerLiteral: UInt16(port)), using: .tcp)
        let resumed = ResumeOnce(continuation)
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                resumed.resume(true)
                connection.cancel()
            case .failed, .waiting:
                resumed.resume(false)
                connection.cancel()
            default: break
            }
        }
        connection.start(queue: .global())
    }
}

private final class ResumeOnce: @unchecked Sendable {
    // Guarded by `lock`; NWConnection may report several terminal states.
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?
    init(_ continuation: CheckedContinuation<Bool, Never>) { self.continuation = continuation }
    func resume(_ value: Bool) {
        lock.lock()
        let c = continuation
        continuation = nil
        lock.unlock()
        c?.resume(returning: value)
    }
}
