import BSONCore
import BisonDomain
import Foundation
import MongoCore
import MongoTestSupport
import SuiteCore
import SuiteTestSupport
import Testing

@testable import BisonDriver

private struct OneHostResolver: DNSResolver {
    func srvRecords(for name: String) async throws -> [SRVRecord] {
        [SRVRecord(port: 1, target: "nowhere.example.net.")]
    }
    func txtRecords(for name: String) async throws -> [String] { [] }
}

private struct NoRecordsResolver: DNSResolver {
    func srvRecords(for name: String) async throws -> [SRVRecord] { [] }
    func txtRecords(for name: String) async throws -> [String] { [] }
}

private func run(_ connector: LiveDatabaseConnector, _ uri: String) async -> [ConnectionTestStep] {
    var final: [ConnectionTestStep.Kind: ConnectionTestStep] = [:]
    var order: [ConnectionTestStep.Kind] = []
    for await step in connector.test(ConnectionProfile(name: "t", uri: uri)) {
        if final[step.kind] == nil { order.append(step.kind) }
        final[step.kind] = step
    }
    return order.compactMap { final[$0] }
}

private func isPassed(_ step: ConnectionTestStep?) -> Bool {
    if case .passed? = step?.status { true } else { false }
}

private func isSkipped(_ step: ConnectionTestStep?) -> Bool {
    if case .skipped? = step?.status { true } else { false }
}

@Test("an invalid URI fails the test immediately", .spec("CONN-05"))
func testInvalidURI() async {
    let steps = await run(LiveDatabaseConnector(), "mongodb://h:0")
    #expect(steps.count == 1 && steps[0].isFailure)
}

@Test("an unreachable host fails at Connect and skips the rest", .spec("CONN-05"))
func testUnreachable() async {
    let steps = await run(LiveDatabaseConnector(serverSelectionTimeoutMS: 300), "mongodb://127.0.0.1:1")
    #expect(steps.map(\.kind) == [.resolve, .connect, .authenticate, .server])
    #expect(isSkipped(steps[0]) && steps[1].isFailure && isSkipped(steps[2]) && isSkipped(steps[3]))
    #expect(steps[1].duration != nil)
}

@Test("SRV lookups that find nothing explain how to fix the host name", .spec("CONN-05"))
func srvNoRecords() async {
    let steps = await run(LiveDatabaseConnector(resolver: NoRecordsResolver()), "mongodb+srv://nope.example.net")
    guard case .failed(let problem)? = steps.first?.status else {
        Issue.record("expected a resolve failure")
        return
    }
    #expect(problem.title == "No cluster found at nope.example.net")
    #expect(problem.recoverySuggestion?.contains("Atlas") == true)
    #expect(steps.dropFirst().allSatisfy(isSkipped))
}

@Test("a resolved SRV host list passes the Resolve step", .spec("CONN-05"))
func srvResolved() async {
    let steps = await run(
        LiveDatabaseConnector(resolver: OneHostResolver(), serverSelectionTimeoutMS: 200),
        "mongodb+srv://cluster.example.net")
    guard case .passed(let detail)? = steps.first?.status else {
        Issue.record("expected resolve to pass: \(steps)")
        return
    }
    #expect(detail == "1 host")
    #expect(steps[1].isFailure)  // the made-up host can't be reached
}

@Test("the Server step: supported, too old, and failures")
func serverStep() throws {
    let modern = LiveDatabaseConnector.serverStep(.success(["version": "8.0.4"]), host: "h", duration: .zero)
    #expect(modern.status == .passed("MongoDB 8.0.4"))
    let old = LiveDatabaseConnector.serverStep(.success(["version": "4.2.1"]), host: "h", duration: .zero)
    #expect(old.isFailure)
    let unknown = LiveDatabaseConnector.serverStep(.success([:]), host: "h", duration: .zero)
    #expect(unknown.status == .passed("MongoDB ?"))
    let failed = LiveDatabaseConnector.serverStep(
        .failure(MongoError(domain: .server, rawDomain: 17, code: 13, message: "no")), host: "h", duration: .zero)
    guard case .failed(let problem) = failed.status else {
        Issue.record("expected a failure")
        return
    }
    #expect(problem.title == "Not allowed")
}

@Test("explanations: topology, signed-in user, supported versions")
func explanations() throws {
    #expect(LiveDatabaseConnector.topology(["msg": "isdbgrid"], tls: false) == "Sharded cluster (mongos)")
    #expect(LiveDatabaseConnector.topology(["setName": "rs0"], tls: true) == "Replica set rs0 · TLS")
    #expect(
        LiveDatabaseConnector.topology(["setName": "rs0"], tls: true, verified: false)
            == "Replica set rs0 · TLS (unverified)")
    #expect(LiveDatabaseConnector.topology([:], tls: false) == "Standalone server")
    let status = try BSONDocument([
        (
            "authInfo",
            .document([
                "authenticatedUsers": .array(BSONDocument(array: [.document(["user": "ann", "db": "admin"])]))
            ])
        )
    ])
    #expect(LiveDatabaseConnector.signedIn(status) == "Signed in as ann (admin)")
    #expect(LiveDatabaseConnector.signedIn([:]) == "Signed in")
    #expect(LiveDatabaseConnector.isSupported(version: "8.0.4"))
    #expect(LiveDatabaseConnector.isSupported(version: "4.4.0"))
    #expect(!LiveDatabaseConnector.isSupported(version: "4.2.24"))
    #expect(LiveDatabaseConnector.isSupported(version: "weird"))
}

@Test("failure hints for Atlas IP lists, TLS and the auth database", .spec("CONN-05"))
func hints() throws {
    let atlas = try MongoURI(parsing: "mongodb://a.x.mongodb.net")
    let selection = MongoError(domain: .client, rawDomain: 13, code: 13053, message: "No suitable servers found")
    #expect(
        LiveDatabaseConnector.connectProblem(selection, host: "h", uri: atlas).recoverySuggestion?.contains(
            "Network Access") == true)
    let tls = MongoError(domain: .client, rawDomain: 3, code: 1, message: "TLS handshake failed: certificate")
    let noTLS = try MongoURI(parsing: "mongodb://h")
    #expect(LiveDatabaseConnector.connectProblem(tls, host: "h", uri: noTLS).title.contains("TLS"))
    #expect(
        LiveDatabaseConnector.connectProblem(tls, host: "h", uri: atlas.withTLS).recoverySuggestion?.contains("CA")
            == true)
    #expect(LiveDatabaseConnector.connectProblem(FakeFailure(), host: "h", uri: noTLS).title == "Something went wrong")

    let auth = MongoError(domain: .server, rawDomain: 17, code: 18, message: "Authentication failed.")
    let withSource = try MongoURI(parsing: "mongodb://u@h/?authSource=shop")
    #expect(
        LiveDatabaseConnector.authProblem(auth, host: "h", uri: withSource).recoverySuggestion?.contains("“shop”")
            == true)
    #expect(LiveDatabaseConnector.authProblem(FakeFailure(), host: "h", uri: withSource).details != nil)

    #expect(LiveDatabaseConnector.dnsProblem(FakeFailure(), host: "h").title == "Couldn't look up h")
    #expect(
        LiveDatabaseConnector.dnsProblem(SeedListResolver.Failure.multipleTXTRecords, host: "h").title.contains(
            "rejected"))
}

private struct FakeFailure: Error {}

extension MongoURI {
    fileprivate var withTLS: MongoURI {
        var copy = self
        copy.tls = true
        return copy
    }
}

@Suite(.integrationOnly)
struct ConnectionTesterIntegrationTests {
    @Test("a healthy replica set passes connect and server; auth is skipped without a user", .spec("CONN-05"))
    func healthy() async throws {
        let uri = try await TestCluster.shared().uri
        let steps = await run(LiveDatabaseConnector(), uri)
        #expect(steps.map(\.kind) == [.resolve, .connect, .authenticate, .server])
        guard case .passed(let topology) = steps[1].status, case .passed(let server) = steps[3].status else {
            Issue.record("expected connect and server to pass: \(steps)")
            return
        }
        #expect(topology.hasPrefix("Replica set"))
        #expect(server.hasPrefix("MongoDB "))
        #expect(isSkipped(steps[2]))
    }

    @Test("sign-in with a real user passes; a wrong password fails at Authenticate", .spec("CONN-03", "CONN-05"))
    func authentication() async throws {
        let base = try MongoURI(parsing: try await TestCluster.shared().uri)
        let database = TestCluster.uniqueDatabaseName(prefix: "auth")
        let admin = try await MongoPool.open(uri: base.string)
        _ = try await admin.command(
            ["createUser": "ann", "pwd": "s3cret", "roles": .array(BSONDocument(array: []))], database: database)

        var good = base
        good.username = "ann"
        good.password = "s3cret"
        good.authSource = database
        var steps = await run(LiveDatabaseConnector(), good.string)
        #expect(steps[2].status == .passed("Signed in as ann (\(database))"))

        var bad = good
        bad.password = "wrong"
        steps = await run(LiveDatabaseConnector(), bad.string)
        guard case .failed(let problem) = steps[2].status else {
            Issue.record("expected authentication to fail: \(steps)")
            return
        }
        #expect(problem.recoverySuggestion?.contains(database) == true)
        #expect(steps[3].status == .skipped("Not reached"))

        var broken = good
        broken.setOption("authMechanism", "BOGUS")  // connects anonymously, then the real URI is rejected
        steps = await run(LiveDatabaseConnector(), broken.string)
        #expect(steps[2].isFailure)

        _ = try await admin.command(["dropDatabase": 1], database: database)
        _ = try await admin.command(["dropUser": "ann"], database: database)
        await admin.close()
    }

    // QA F-M2-4: a SHA-256-only user tried with SCRAM-SHA-1 was told only to check the password.
    @Test(
        "a sign-in refused under a forced SCRAM version names it, in Test Connection and on connect", .spec("CONN-03"))
    func forcedMechanism() async throws {
        let base = try MongoURI(parsing: try await TestCluster.shared().uri)
        let database = TestCluster.uniqueDatabaseName(prefix: "auth")
        let admin = try await MongoPool.open(uri: base.string)
        _ = try await admin.command(
            [
                "createUser": "bea", "pwd": "s3cret", "roles": .array(BSONDocument(array: [])),
                "mechanisms": .array(BSONDocument(array: ["SCRAM-SHA-256"])),
            ], database: database)
        var sha1 = base
        sha1.username = "bea"
        sha1.password = "s3cret"
        sha1.authSource = database
        sha1.authMechanism = .scramSHA1
        let steps = await run(LiveDatabaseConnector(), sha1.string)
        guard case .failed(let problem) = steps[2].status else {
            Issue.record("expected authentication to fail: \(steps)")
            return
        }
        #expect(problem.recoverySuggestion?.contains("asks for SCRAM-SHA-1 (authMechanism)") == true)
        // Tagged as a sign-in failure, so agents never read the authSource or mechanism it names (MCP-36).
        let error = await #expect(throws: SignInFailure.self) {
            _ = try await LiveDatabaseConnector().connect(to: ConnectionProfile(name: "t", uri: sha1.string))
        }
        #expect(error?.problem.recoverySuggestion == problem.recoverySuggestion)
        _ = try await admin.command(["dropUser": "bea"], database: database)
        await admin.close()
    }

    // QA F-M2-7: connecting from the sidebar called a TLS failure "Can't reach" and sent the user to check the network.
    @Test(
        "TLS against a server without it reads the same on connect as in Test Connection", .spec("CONN-04", "CONN-06"))
    func tlsAgainstPlainServer() async throws {
        let plain = try MongoURI(parsing: try await TestCluster.shared().uri)
        let host = try #require(plain.hosts.first)
        let uri =
            "mongodb://\(host.name):\(host.port ?? 27017)/?tls=true&directConnection=true&serverSelectionTimeoutMS=1500"
        let steps = await run(LiveDatabaseConnector(), uri)
        guard case .failed(let tested) = steps[1].status else {
            Issue.record("expected Connect to fail: \(steps)")
            return
        }
        #expect(tested.message == "The server didn't answer the TLS handshake.")
        let error = await #expect(throws: Problem.self) {
            _ = try await LiveDatabaseConnector().connect(to: ConnectionProfile(name: "t", uri: uri))
        }
        #expect(error?.title == tested.title && error?.message == tested.message)
        #expect(error?.recoverySuggestion?.contains("turn TLS off") == true)
    }
}

// QA F-M2-6: every TLS failure said to choose a CA file.
@Test("TLS failures are told apart by cause, wherever libmongoc puts them", .spec("CONN-04", "CONN-05"))
func tlsCauses() throws {
    let cases: [(String, TLSFailure?)] = [
        (
            "No suitable servers found: `serverSelectionTimeoutMS` expired: [TLS handshake failed: Operation timed out]. Topology type: Single",
            .notTLSServer
        ),
        ("TLS handshake failed: error:0A00010B:SSL routines::wrong version number", .notTLSServer),
        ("TLS handshake failed: certificate verify failed (64): IP address mismatch", .hostMismatch),
        ("TLS handshake failed: certificate verify failed (62): hostname mismatch", .hostMismatch),
        ("TLS handshake failed: Failed certificate verification", .hostMismatch),
        ("TLS handshake failed: certificate verify failed (20): unable to get local issuer certificate", .untrustedCA),
        ("TLS handshake failed: certificate verify failed (18): self-signed certificate", .untrustedCA),
        ("TLS handshake failed: certificate verify failed (10): certificate has expired", .expired),
        ("TLS handshake failed: certificate verify failed (23): certificate revoked", .other),
        ("Failed to create TLS stream", .clientSetup), ("Failed initialize TLS state.", .clientSetup),
        ("TLS handshake failed.", .other),
        ("No suitable servers found: [connection refused calling hello on '127.0.0.1:1']", nil),
    ]
    for (message, cause) in cases { #expect(TLSFailure(message: message) == cause, "\(message)") }

    let tls = try MongoURI(parsing: "mongodb://db.example.com/?tls=true")
    func problem(_ message: String) -> Problem {
        LiveDatabaseConnector.connectProblem(
            MongoError(domain: .client, rawDomain: 15, code: 13053, message: message), host: "db.example.com", uri: tls)
    }
    let mismatch = problem("TLS handshake failed: certificate verify failed (64): IP address mismatch")
    #expect(mismatch.title == "The TLS handshake with db.example.com failed")
    #expect(mismatch.message == "The server's certificate isn't for “db.example.com”.")
    #expect(mismatch.recoverySuggestion?.contains("Allow invalid host names") == true)
    #expect(mismatch.details?.contains("IP address mismatch") == true)  // libmongoc's words, under Details
    #expect(
        problem("TLS handshake failed: certificate verify failed (10): x").recoverySuggestion?.contains("date") == true)
    #expect(problem("Failed to create TLS stream").recoverySuggestion?.contains("password") == true)
    #expect(
        problem("TLS handshake failed: certificate verify failed (20): x").recoverySuggestion?.contains("CA file")
            == true)
    #expect(problem("TLS handshake failed: who knows").message == "TLS handshake failed: who knows")
    #expect(problem("SSL support isn't there").title == "The TLS handshake with db.example.com failed")
}

@Test("a sign-in hint names the auth database, and a SCRAM version the connection string forces", .spec("CONN-03"))
func signInHints() throws {
    let plain = try MongoURI(parsing: "mongodb://u@h/?authSource=shop")
    #expect(LiveDatabaseConnector.signInSuggestion(plain).contains("“shop”"))
    #expect(!LiveDatabaseConnector.signInSuggestion(plain).contains("authMechanism"))
    let forced = try MongoURI(parsing: "mongodb://u@h/?authMechanism=SCRAM-SHA-256")
    #expect(
        LiveDatabaseConnector.signInSuggestion(forced).hasSuffix(
            "The connection string also asks for SCRAM-SHA-256 (authMechanism): if the user wasn't created for it, remove authMechanism so the server chooses."
        ))
    let x509 = try MongoURI(parsing: "mongodb://h/?authMechanism=MONGODB-X509&tls=true")
    #expect(!LiveDatabaseConnector.signInSuggestion(x509).contains("authMechanism"))
}

@Test(
    "a cancelled test opens no pool: it stops before Connect, so a tunnel it went through can go",
    .spec("CONN-05", "CONN-16"), .timeLimit(.minutes(3)))
func cancelledTestOpensNothing() async {
    let connector = LiveDatabaseConnector(serverSelectionTimeoutMS: 60_000)
    let steps = await Task {
        withUnsafeCurrentTask { $0?.cancel() }
        var steps: [ConnectionTestStep] = []
        // A host that never answers: had it tried, this would wait for the minute-long server selection.
        await connector.test(ConnectionProfile(name: "t", uri: "mongodb://10.255.255.1:27017")) { steps.append($0) }
        return steps
    }.value
    #expect(steps.map(\.kind) == [.resolve] && steps.allSatisfy { !$0.isFailure })
}

@Test(
    "failing to reach MongoDB through a tunnel never names the SSH server: agents read MongoDB's problems",
    .spec("MCP-36", "CONN-16"), .timeLimit(.minutes(3)))
func tunnelHintNamesNoSSHServer() {
    let profile = ConnectionProfile(
        name: "x", uri: "mongodb://db.internal", ssh: SSHSettings(host: "workbastion", port: 2222, username: "admin"))
    let unreachable = MongoError(domain: .client, rawDomain: 0, code: 0, message: "No suitable servers found")
    let explained = LiveDatabaseConnector.throughTunnel(
        Problem(title: "Can't reach db.internal", message: "No server responded in time."), error: unreachable,
        profile: profile)
    let text = [explained.title, explained.message, explained.recoverySuggestion ?? ""].joined(separator: " ")
    #expect(text.contains("db.internal:27017") && text.contains("the SSH server"))
    #expect(!text.contains("workbastion") && !text.contains("2222") && !text.contains("admin"))
}

@Test("the default test (fakes) reports one connect step")
func defaultTest() async {
    var steps: [ConnectionTestStep] = []
    let connector = InMemoryDatabaseConnector(failingHosts: ["down:1"])
    for await step in connector.test(ConnectionProfile(name: "x", uri: "mongodb://up:1")) { steps.append(step) }
    #expect(steps.count == 2 && isPassed(steps.last))
    steps = []
    for await step in connector.test(ConnectionProfile(name: "x", uri: "mongodb://down:1")) { steps.append(step) }
    #expect(steps.last?.isFailure == true)
    #expect(ConnectionTestStep.Kind.allCases.allSatisfy { !$0.title.isEmpty })
}
