import BSONCore
import BisonDomain
import Foundation
import MongoCore
import SuiteCore

extension LiveDatabaseConnector {
    /// Test Connection (CONN-05): resolve SRV → connect (no credentials) → authenticate → server info, each
    /// step timed, with fixes for the common Atlas failures (IP access list, SRV DNS, TLS, auth database).
    ///
    /// Every pool it opens is closed before it returns, and a cancelled test opens none after: through an SSH tunnel,
    /// the tunnel frees its port only then, so no handshake (or credential) can reach whatever binds the port next
    /// (ARCHITECTURE §4.4). A step under way finishes first: libmongoc's server selection can't be interrupted.
    public func test(_ profile: ConnectionProfile, report: (ConnectionTestStep) -> Void) async {
        await runTest(profile, report: report)
    }

    func runTest(_ profile: ConnectionProfile, report: (ConnectionTestStep) -> Void) async {
        let host = profile.displayHost
        let parsed: MongoURI
        do {
            parsed = try MongoURI(parsing: profile.uri)
        } catch {
            report(
                ConnectionTestStep(
                    .connect,
                    .failed(
                        Problem(
                            title: String(
                                localized: "connectionTester.theConnectionStringIsnt",
                                defaultValue: "The connection string isn't valid"), message: error.message))))
            return
        }

        // 1. Resolve. Through an SSH tunnel the connection string names the tunnel's local port (CONN-16).
        var uri: String
        do {
            uri = try Self.uriToOpen(profile)
        } catch {
            report(ConnectionTestStep(.connect, .failed(error)))
            skip(after: .connect, report: report)
            return
        }
        if parsed.isSRV {
            report(ConnectionTestStep(.resolve, .running))
            let started = ContinuousClock.now
            do {
                uri = try await SeedListResolver.resolve(profile.uri, using: resolver)
                let hosts = (try? MongoURI(parsing: uri).hosts.count) ?? 0
                report(
                    ConnectionTestStep(
                        .resolve,
                        .passed(
                            String(
                                AttributedString(
                                    localized: "connectionTester.hosts", defaultValue: "^[\(hosts) host](inflect: true)"
                                ).characters)),
                        duration: ContinuousClock.now - started)
                )
            } catch {
                report(
                    ConnectionTestStep(
                        .resolve, .failed(Self.dnsProblem(error, host: host)), duration: ContinuousClock.now - started))
                skip(after: .resolve, report: report)
                return
            }
        } else {
            report(
                ConnectionTestStep(
                    .resolve,
                    .skipped(
                        String(
                            localized: "connectionTester.notAnSrvConnection",
                            defaultValue: "Not an SRV connection string"))))
        }

        // A cancelled test opens nothing more (each check below sits before a pool would open).
        guard !Task.isCancelled else { return }

        // 2. Connect without credentials: separates network/TLS problems from sign-in problems.
        report(ConnectionTestStep(.connect, .running))
        let started = ContinuousClock.now
        var anonymous = (try? MongoURI(parsing: uri)) ?? parsed
        anonymous.username = nil
        anonymous.password = nil
        anonymous.authMechanism = nil
        anonymous.authSource = nil
        do {
            // Timed before the pool closes: closing isn't part of connecting.
            let (hello, duration) = try await withPool(anonymous.string) { pool in
                (try await pool.hello(), ContinuousClock.now - started)
            }
            report(
                ConnectionTestStep(
                    .connect, .passed(Self.topology(hello, tls: parsed.usesTLS, verified: !parsed.weakensTLS)),
                    duration: duration))
        } catch {
            guard !Task.isCancelled else { return }
            let problem = Self.throughTunnel(
                Self.connectProblem(error, host: host, uri: parsed), error: error, profile: profile)
            report(ConnectionTestStep(.connect, .failed(problem), duration: ContinuousClock.now - started))
            skip(after: .connect, report: report)
            return
        }

        // 3. Authenticate and 4. Server, on one pool: the one with the credentials, never opened once cancelled.
        guard !Task.isCancelled else { return }
        let needsAuth = parsed.username != nil || parsed.authMechanism == .x509 || parsed.authMechanism == .aws
        let pool: MongoPool
        do {
            pool = try await openPool(needsAuth ? uri : anonymous.string)
        } catch {
            report(ConnectionTestStep(.authenticate, .failed(Problem.unexpected(error))))
            skip(after: .authenticate, report: report)
            return
        }
        await authenticateAndDescribe(pool, needsAuth: needsAuth, host: host, uri: parsed, report: report)
        await pool.close()
    }

    /// The Authenticate and Server steps on `pool`; the caller closes it.
    private func authenticateAndDescribe(
        _ pool: MongoPool, needsAuth: Bool, host: String, uri parsed: MongoURI, report: (ConnectionTestStep) -> Void
    ) async {
        if needsAuth {
            report(ConnectionTestStep(.authenticate, .running))
            let started = ContinuousClock.now
            do {
                let status = try await pool.metadata.runCommand(["connectionStatus": 1], database: "admin")
                report(
                    ConnectionTestStep(
                        .authenticate, .passed(Self.signedIn(status)), duration: ContinuousClock.now - started))
            } catch {
                guard !Task.isCancelled else { return }
                report(
                    ConnectionTestStep(
                        .authenticate, .failed(Self.authProblem(error, host: host, uri: parsed)),
                        duration: ContinuousClock.now - started))
                skip(after: .authenticate, report: report)
                return
            }
        } else {
            report(
                ConnectionTestStep(
                    .authenticate,
                    .skipped(String(localized: "connectionTester.noUserName", defaultValue: "No user name"))))
        }
        guard !Task.isCancelled else { return }

        // 4. Server
        report(ConnectionTestStep(.server, .running))
        let started = ContinuousClock.now
        let info: Result<BSONDocument, any Error>
        do {
            info = .success(try await pool.metadata.runCommand(["buildInfo": 1], database: "admin"))
        } catch {
            info = .failure(error)
        }
        report(Self.serverStep(info, host: host, duration: ContinuousClock.now - started))
    }

    /// Opens a pool for `body` and closes it before returning, whatever `body` does: nothing a step opens outlives it.
    private func withPool<Value>(_ uri: String, _ body: (MongoPool) async throws -> Value) async throws -> Value {
        let pool = try await openPool(uri)
        let result: Result<Value, any Error>
        do {
            result = .success(try await body(pool))
        } catch {
            result = .failure(error)
        }
        await pool.close()
        return try result.get()
    }

    /// The Server step from `buildInfo` (or its failure).
    static func serverStep(_ info: Result<BSONDocument, any Error>, host: String, duration: Duration)
        -> ConnectionTestStep
    {
        switch info {
        case .success(let info):
            let version: String = if case .string(let v) = info["version"] { v } else { "?" }
            guard isSupported(version: version) else {
                return ConnectionTestStep(
                    .server,
                    .failed(
                        Problem(
                            title: String(
                                localized: "connectionTester.mongodbIsntSupported",
                                defaultValue: "MongoDB \(version) isn't supported"),
                            message: String(
                                localized: "connectionTester.needsMongoDB44",
                                defaultValue: "Tallhorn needs MongoDB 4.4 or later."),
                            recoverySuggestion: String(
                                localized: "connectionTester.upgradeTheServerTo",
                                defaultValue: "Upgrade the server to connect with Tallhorn."))),
                    duration: duration)
            }
            return ConnectionTestStep(.server, .passed("MongoDB \(version)"), duration: duration)
        case .failure(let error):
            let problem = LiveDatabaseClient.problem(for: error, host: host) as? Problem ?? Problem.unexpected(error)
            return ConnectionTestStep(.server, .failed(problem), duration: duration)
        }
    }

    private func openPool(_ uri: String) async throws -> MongoPool {
        let caFile = try await LiveDatabaseConnector.caFile(for: uri, trustBundleURL: trustBundleURL)
        return try await MongoPool.open(
            uri: uri, configuration: Self.poolConfiguration(caFile: caFile, timeoutMS: serverSelectionTimeoutMS))
    }

    /// A test's pools live for one step, so their servers are polled: a streaming monitor holds up each close for up
    /// to 500 ms (QA F-M2-3: the Connect step read 600 ms against a local server).
    static func poolConfiguration(caFile: String?, timeoutMS: Int32) -> MongoPool.Configuration {
        MongoPool.Configuration(caFile: caFile, serverSelectionTimeoutMS: timeoutMS, serverMonitoring: .polling)
    }

    private func skip(after failed: ConnectionTestStep.Kind, report: (ConnectionTestStep) -> Void) {
        for step in ConnectionTestStep.notReached(after: failed) { report(step) }
    }

    // MARK: Explanations (pure; unit tested)

    static func topology(_ hello: BSONDocument, tls: Bool, verified: Bool = true) -> String {
        let suffix =
            tls
            ? (verified
                ? " · TLS" : String(localized: "connectionTester.tlsUnverified", defaultValue: " · TLS (unverified)"))
            : ""
        if case .string("isdbgrid") = hello["msg"] {
            return String(localized: "connectionTester.shardedClusterMongos", defaultValue: "Sharded cluster (mongos)")
                + suffix
        }
        if case .string(let set) = hello["setName"] {
            return String(localized: "connectionTester.replicaSet", defaultValue: "Replica set \(set)") + suffix
        }
        return String(localized: "connectionTester.standaloneServer", defaultValue: "Standalone server") + suffix
    }

    static func signedIn(_ status: BSONDocument) -> String {
        guard case .document(let auth)? = status["authInfo"], case .array(let users)? = auth["authenticatedUsers"],
            case .document(let user)? = users.values.first, case .string(let name)? = user["user"]
        else { return String(localized: "connectionTester.signedIn", defaultValue: "Signed in") }
        let database: String = if case .string(let db)? = user["db"] { db } else { "admin" }
        return String(localized: "connectionTester.signedInAs", defaultValue: "Signed in as \(name) (\(database))")
    }

    static func isSupported(version: String) -> Bool {
        let parts = version.split(separator: ".").compactMap { Int($0) }
        guard parts.count >= 2 else { return true }
        return (parts[0], parts[1]) >= (4, 4)
    }

    static func dnsProblem(_ error: any Error, host: String) -> Problem {
        let details = String(describing: error)
        if let failure = error as? SeedListResolver.Failure, case .noRecords = failure {
            return Problem(
                title: String(
                    localized: "connectionTester.noClusterFoundAt", defaultValue: "No cluster found at \(host)"),
                message: String(
                    localized: "connectionTester.dnsHasNoSrv",
                    defaultValue: "DNS has no SRV records for this host name."),
                recoverySuggestion: String(
                    localized: "connectionTester.checkTheHostName",
                    defaultValue:
                        "Check the host name — copy the connection string again from Atlas (Connect ▸ Drivers)."),
                details: details)
        }
        if error is SeedListResolver.Failure {
            return Problem(
                title: String(
                    localized: "connectionTester.theDnsRecordsFor",
                    defaultValue: "The DNS records for \(host) were rejected"), message: details,
                recoverySuggestion: String(
                    localized: "connectionTester.checkWithWhoeverManages",
                    defaultValue: "Check with whoever manages this cluster's DNS."),
                details: details)
        }
        return Problem(
            title: String(localized: "connectionTester.couldntLookUp", defaultValue: "Couldn't look up \(host)"),
            message: String(localized: "connectionTester.theDnsLookupFailed", defaultValue: "The DNS lookup failed."),
            recoverySuggestion: String(
                localized: "connectionTester.checkYourNetworkOr",
                defaultValue: "Check your network or VPN, then try again."), details: details)
    }

    static func connectProblem(_ error: any Error, host: String, uri: MongoURI) -> Problem {
        guard let mongo = error as? MongoError else { return Problem.unexpected(error) }
        if let failure = TLSFailure(message: mongo.message) {
            return failure.problem(host: host, uri: uri, error: mongo)
        }
        let text = mongo.message.lowercased()
        if ["tls", "ssl", "certificate", "handshake"].contains(where: text.contains) {
            return TLSFailure.other.problem(host: host, uri: uri, error: mongo)
        }
        var problem = mongo.problem(host: host)
        if uri.hosts.contains(where: { $0.name.lowercased().hasSuffix(".mongodb.net") }) {
            problem.recoverySuggestion = String(
                localized: "connectionTester.inAtlasAddYour",
                defaultValue: "In Atlas, add your current IP address under Network Access, then try again.")
        }
        return problem
    }

    static func authProblem(_ error: any Error, host: String, uri: MongoURI) -> Problem {
        guard let mongo = error as? MongoError else { return Problem.unexpected(error) }
        var problem = mongo.problem(host: host)
        if mongo.isAuthenticationFailure { problem.recoverySuggestion = signInSuggestion(uri) }
        return problem
    }

    /// What to check when the server refuses the sign-in. The server never says why, so this names what the
    /// connection string decides: the database the user is looked up in, and a SCRAM version it forces (QA F-M2-4: a
    /// SHA-256-only user tried with SCRAM-SHA-1 was told only to check the password).
    static func signInSuggestion(_ uri: MongoURI) -> String {
        let source = uri.authSource ?? uri.database ?? "admin"
        let credentials = String(
            localized: "connectionTester.checkTheUserName",
            defaultValue:
                "Check the user name and password. The user is looked up in “\(source)”; Atlas database users live in “admin” (authSource=admin)."
        )
        guard let mechanism = uri.authMechanism, mechanism == .scramSHA1 || mechanism == .scramSHA256 else {
            return credentials
        }
        let name = mechanism.displayName
        let forced = String(
            localized: "connectionTester.mechanismMayNotMatch",
            defaultValue:
                "The connection string also asks for \(name) (authMechanism): if the user wasn't created for it, remove authMechanism so the server chooses."
        )
        return credentials + " " + forced
    }
}
