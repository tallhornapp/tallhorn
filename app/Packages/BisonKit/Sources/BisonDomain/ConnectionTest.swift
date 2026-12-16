import Foundation
import SuiteCore

/// One step of "Test Connection" (CONN-05).
public struct ConnectionTestStep: Identifiable, Hashable, Sendable {
    /// In the order they run: the SSH tunnel's steps (CONN-16) come first, when the connection uses one.
    public enum Kind: String, CaseIterable, Sendable {
        case sshServer, sshHostKey, sshSignIn, sshTunnel
        case resolve, connect, authenticate, server

        public var title: String {
            switch self {
            case .sshServer: String(localized: "connectionTest.sshServer", defaultValue: "SSH Server")
            case .sshHostKey: String(localized: "connectionTest.sshHostKey", defaultValue: "SSH Host Key")
            case .sshSignIn: String(localized: "connectionTest.sshSignIn", defaultValue: "SSH Sign-In")
            case .sshTunnel: String(localized: "connectionTest.sshTunnel", defaultValue: "SSH Tunnel")
            case .resolve: String(localized: "connectionTest.resolveDnsSrv", defaultValue: "Resolve DNS (SRV)")
            case .connect: String(localized: "common.connect", defaultValue: "Connect")
            case .authenticate: String(localized: "connectionTest.authenticate", defaultValue: "Authenticate")
            case .server: String(localized: "connectionTest.server", defaultValue: "Server")
            }
        }
    }

    /// Every step after `kind`, skipped because `kind` failed.
    public static func notReached(after kind: Kind) -> [ConnectionTestStep] {
        guard let index = Kind.allCases.firstIndex(of: kind) else { return [] }
        return Kind.allCases[(index + 1)...].map { later in
            ConnectionTestStep(
                later, .skipped(String(localized: "connectionTester.notReached", defaultValue: "Not reached")))
        }
    }

    public enum Status: Hashable, Sendable {
        case running
        /// Passed, with a short human-readable detail ("3 hosts", "Replica set rs0").
        case passed(String)
        case failed(Problem)
        /// Not applicable (e.g. no SRV) or not reached because an earlier step failed.
        case skipped(String)
    }

    public var kind: Kind
    public var status: Status
    public var duration: Duration?
    public var id: Kind { kind }

    public init(_ kind: Kind, _ status: Status, duration: Duration? = nil) {
        self.kind = kind
        self.status = status
        self.duration = duration
    }

    public var isFailure: Bool {
        if case .failed = status { true } else { false }
    }
}

/// A connection whose server refused to sign in. `problem` is what the user reads, and it names the connection
/// string's authentication database and mechanism; agents hear only `agentText` (MCP-36).
public nonisolated struct SignInFailure: Error, Sendable, Hashable {
    public var problem: Problem

    public init(_ problem: Problem) { self.problem = problem }

    /// What agents hear: plain English naming only the connection.
    public static func agentText(connection name: String) -> String {
        "Signing in to “\(name)” failed. The user can see why in Tallhorn."
    }
}

extension DatabaseConnector {
    /// A simple test for connectors without step detail: connect, list databases, close (always, before returning).
    public func test(_ profile: ConnectionProfile, report: (ConnectionTestStep) -> Void) async {
        report(ConnectionTestStep(.connect, .running))
        let started = ContinuousClock.now
        do {
            let client = try await connect(to: profile)
            let databases: [DatabaseInfo]
            do {
                databases = try await client.listDatabases()
            } catch {
                await client.close()
                throw error
            }
            await client.close()
            report(
                ConnectionTestStep(
                    .connect,
                    .passed(
                        String(
                            AttributedString(
                                localized: "connectionTest.databases",
                                defaultValue: "^[\(databases.count) database](inflect: true)"
                            ).characters)),
                    duration: ContinuousClock.now - started))
        } catch {
            report(
                ConnectionTestStep(
                    .connect, .failed((error as? SignInFailure)?.problem ?? Problem.unexpected(error)),
                    duration: ContinuousClock.now - started))
        }
    }

    /// The test's steps as a stream, which ends once the test is over and has closed what it opened. Ending the
    /// stream early cancels the test, which still closes what it opened, without anyone waiting for it: callers that
    /// stop something the test went through afterwards (Test Connection's SSH tunnel) use `test(_:report:)`.
    public func test(_ profile: ConnectionProfile) -> AsyncStream<ConnectionTestStep> {
        AsyncStream { continuation in
            let task = Task {
                await test(profile) { continuation.yield($0) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
