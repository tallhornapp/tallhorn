import Foundation

/// A real MongoDB deployment for functional tests, started once and reused across test runs.
///
/// Resolution order:
/// 1. `BISON_TEST_MONGODB_URI` — use an externally managed server (CI service, a developer's own).
/// 2. An already-running `mongodb-runner` cluster with the expected id.
/// 3. Start one with the repository's pinned `mongodb-runner` (`app/scripts/mongodb-runner.sh`; it downloads server
///    binaries on first use).
///
/// Clusters are left running between test processes for speed; `app/scripts/test.sh` stops them.
/// Tests must isolate themselves with `TestCluster.uniqueDatabaseName()` and drop what they create.
public actor TestCluster {
    public enum Topology: String, Sendable, CaseIterable {
        case standalone
        case replicaSet = "replset"
        case sharded
    }

    public nonisolated let uri: String
    public nonisolated let topology: Topology

    private init(uri: String, topology: Topology) {
        self.uri = uri
        self.topology = topology
    }

    private static let registry = Registry { topology, environment in
        if let external = environment["BISON_TEST_MONGODB_URI"], !external.isEmpty { return external }
        let version = TestCluster.version(in: environment)
        return try await MongoRunner(environment: environment)
            .ensureRunning(
                id: TestCluster.clusterID(topology: topology, version: version), topology: topology,
                version: version)
    }

    /// The shared cluster for a topology. Server version comes from `BISON_TEST_MONGODB_VERSION` (default 8.0).
    public static func shared(
        _ topology: Topology = .replicaSet,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async throws -> TestCluster {
        try await registry.cluster(topology: topology, environment: environment)
    }

    /// A database name unique to one test, e.g. `test_3F2A…`. Drop it on teardown.
    public static func uniqueDatabaseName(prefix: String = "test") -> String {
        "\(prefix)_\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(20))"
    }

    // MARK: - Pure helpers (unit tested)

    static func clusterID(topology: Topology, version: String) -> String {
        "bison-test-\(topology.rawValue)-\(version.replacingOccurrences(of: ".", with: "_"))"
    }

    /// Whether the test servers are at least `major` (from `BISON_TEST_MONGODB_VERSION`), for tests of features newer
    /// than the oldest server Bison supports.
    public static func serverIsAtLeast(_ major: Int) -> Bool {
        let version = version(in: ProcessInfo.processInfo.environment)
        return (Int(version.prefix { $0.isNumber }) ?? 0) >= major
    }

    /// `BISON_TEST_MONGODB_VERSION`, or 8.0 when it's unset or empty.
    static func version(in environment: [String: String]) -> String {
        guard let version = environment["BISON_TEST_MONGODB_VERSION"], !version.isEmpty else { return "8.0" }
        return version
    }

    /// Finds `id: mongodb://…` in `mongodb-runner ls` output.
    static func uri(forID id: String, inRunnerList output: String) -> String? {
        output.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { $0.hasPrefix("\(id): ") }
            .map { String($0.dropFirst(id.count + 2)) }
    }

    /// Host/port pairs from a `mongodb://` URI (no SRV).
    static func hosts(inURI uri: String) -> [(host: String, port: Int)] {
        guard let schemeEnd = uri.range(of: "://") else { return [] }
        var rest = uri[schemeEnd.upperBound...]
        if let at = rest.lastIndex(of: "@") { rest = rest[rest.index(after: at)...] }
        let hostList = rest.prefix { $0 != "/" && $0 != "?" }
        return hostList.split(separator: ",").compactMap { entry in
            let parts = entry.split(separator: ":", maxSplits: 1)
            guard let host = parts.first, !host.isEmpty else { return nil }
            let port = parts.count == 2 ? Int(parts[1]) : 27017
            return port.map { (String(host), $0) }
        }
    }

    // MARK: - Registry

    /// One cluster per topology and process. Swift Testing calls `shared` from many tests at once, and the actor is
    /// reentrant while a start is awaited, so a start in flight is shared: two `mongodb-runner start`s for one id
    /// would race each other.
    actor Registry {
        typealias Start = @Sendable (Topology, [String: String]) async throws -> String

        private let start: Start
        private var clusters: [Topology: Task<TestCluster, any Error>] = [:]

        init(start: @escaping Start) {
            self.start = start
        }

        func cluster(topology: Topology, environment: [String: String]) async throws -> TestCluster {
            let task = startingCluster(topology: topology, environment: environment)
            do {
                return try await task.value
            } catch {
                // A failed start isn't kept, so the next request tries again.
                if clusters[topology] == task { clusters[topology] = nil }
                throw error
            }
        }

        /// The start for `topology`: the one already made or in flight, else a new one.
        func startingCluster(topology: Topology, environment: [String: String]) -> Task<TestCluster, any Error> {
            if let existing = clusters[topology] { return existing }
            let start = self.start
            let task = Task { @concurrent in
                TestCluster(uri: try await start(topology, environment), topology: topology)
            }
            clusters[topology] = task
            return task
        }
    }
}

/// Thin wrapper over the repository's pinned `mongodb-runner` CLI.
struct MongoRunner {
    let environment: [String: String]

    enum Failure: Error, CustomStringConvertible {
        case nodeNotFound
        case commandFailed(String, status: Int32, output: String)
        case uriNotReported(String)

        var description: String {
            switch self {
            case .nodeNotFound: "Node.js not found; install it (brew install node) or set BISON_TEST_MONGODB_URI"
            case .commandFailed(let cmd, let status, let output): "`\(cmd)` exited \(status): \(output)"
            case .uriNotReported(let id): "mongodb-runner did not report a URI for \(id)"
            }
        }
    }

    static let searchPaths = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]

    /// `app/scripts/mongodb-runner.sh`: it installs the version pinned in `app/scripts/mongodb-runner/package-lock.json`
    /// (with `npm ci`) and runs it, as `test.sh` and the manual-QA environment do. Found from this file's path:
    /// tests run on the machine that built them.
    static let script = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // MongoTestSupport
        .deletingLastPathComponent()  // Sources
        .deletingLastPathComponent()  // MongoKit
        .deletingLastPathComponent()  // Packages
        .deletingLastPathComponent()  // app
        .appendingPathComponent("scripts/mongodb-runner.sh")

    func ensureRunning(id: String, topology: TestCluster.Topology, version: String) async throws -> String {
        if let uri = TestCluster.uri(forID: id, inRunnerList: try await runner(["ls"])) { return uri }
        _ = try await runner(["start", "-t", topology.rawValue, "--version", version, "--id", id])
        guard let uri = TestCluster.uri(forID: id, inRunnerList: try await runner(["ls"])) else {
            throw Failure.uriNotReported(id)
        }
        return uri
    }

    private func runner(_ arguments: [String]) async throws -> String {
        // The runner is a Node.js program and its first run installs it with npm, from the same directory.
        guard let node = Self.locate("node", path: environment["PATH"]) else { throw Failure.nodeNotFound }
        var env = environment
        env["PATH"] = ([node.deletingLastPathComponent().path] + Self.searchPaths + [environment["PATH"] ?? ""])
            .joined(separator: ":")
        let (status, output) = try await Self.run(Self.script, arguments: arguments, environment: env)
        guard status == 0 else {
            throw Failure.commandFailed(
                "mongodb-runner " + arguments.joined(separator: " "), status: status, output: output)
        }
        return output
    }

    static func locate(_ name: String, path: String?) -> URL? {
        let directories = (path?.split(separator: ":").map(String.init) ?? []) + searchPaths
        return
            directories
            .map { URL(fileURLWithPath: $0).appendingPathComponent(name) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// Runs a command to completion and returns its exit status and combined output.
    static func run(_ executable: URL, arguments: [String], environment: [String: String]) async throws
        -> (Int32, String)
    {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        // Read while the command runs: a pipe holds 64 KB, and a child blocked writing to a full pipe never exits.
        let reader = pipe.fileHandleForReading
        let output = Task { @concurrent in
            var data = Data()
            for try await byte in reader.bytes { data.append(byte) }
            return data
        }
        let status: Int32
        do {
            status = try await withCheckedThrowingContinuation { continuation in
                process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
                do { try process.run() } catch { continuation.resume(throwing: error) }
            }
        } catch {
            // Nothing started, so close the write end ourselves: the read then ends instead of waiting forever.
            try? pipe.fileHandleForWriting.close()
            output.cancel()
            throw error
        }
        return (status, String(decoding: try await output.value, as: UTF8.self))
    }
}
