import BisonDomain
import Foundation
import SuiteCore

/// A connection that failed at its SSH tunnel, before MongoDB (CONN-16): preparing it (its key or config file, its
/// settings, its saved secret) or opening it, or a tunnel that gave up.
///
/// `problem` is what the user reads, and it names the SSH server, its user, its files and how to replace a key. None of
/// that reaches agents (MCP-36): they hear `agentText`, which names only the connection.
public nonisolated struct SSHTunnelFailure: Error, Sendable, Hashable {
    public enum Reason: Sendable, Hashable {
        /// Preparing or opening the tunnel failed, or it gave up after dropping.
        case failed
        /// The server showed a key no one trusted yet, and this connect may not ask the user about it (an agent's, a
        /// link's, a refresh Bison started): it failed instead.
        case hostKeyNotChecked
    }

    public var problem: Problem
    public var reason: Reason

    public init(_ problem: Problem, reason: Reason = .failed) {
        self.problem = problem
        self.reason = reason
    }

    /// What agents hear of a connection that failed this way: plain English naming only the connection.
    public static func agentText(_ reason: Reason, connection name: String) -> String {
        switch reason {
        case .failed:
            "The SSH tunnel for “\(name)” couldn't open. The user can see why in Tallhorn."
        case .hostKeyNotChecked:
            "Tallhorn hasn't checked the SSH server key for “\(name)” yet. Ask the user to connect to it in Tallhorn once."
        }
    }

    /// What the user reads when a connect that may not ask about a new host key met one (CONN-16).
    static func hostKeyNotChecked(connection name: String) -> SSHTunnelFailure {
        SSHTunnelFailure(
            Problem(
                title: String(
                    localized: "sshTunnelFailure.keyNotChecked", defaultValue: "SSH server key not checked yet"),
                message: String(
                    localized: "sshTunnelFailure.keyNotCheckedMessage",
                    defaultValue: "Connect to “\(name)” from the sidebar to check its SSH server's key.")),
            reason: .hostKeyNotChecked)
    }

    /// The trusted key was saved but can't be read: Bison doesn't connect rather than ask about the server again.
    static var unreadableTrustedKey: Problem {
        Problem(
            title: String(
                localized: "sshTunnelFailure.unreadableKey",
                defaultValue: "Tallhorn can't read the trusted SSH host key"),
            message: String(
                localized: "sshTunnelFailure.unreadableKeyMessage",
                defaultValue:
                    "The key saved for this connection's SSH server can't be read, so Tallhorn doesn't connect rather than ask about the server as if it were new."
            ),
            recoverySuggestion: String(
                localized: "sshTunnelFailure.unreadableKeyNextStep",
                defaultValue: "Choose Forget next to Host Key in Edit Connection ▸ SSH, then connect to check the key.")
        )
    }
}

extension ConnectionNode {
    /// Why the connection failed, in words written for agents, when it failed at its SSH tunnel, at a file its
    /// connection string names or at signing in (MCP-36): their problems name the user's servers, users, files and
    /// authentication settings. Nil otherwise
    /// (MongoDB's problems reach agents scrubbed of its hosts).
    public var agentFailureText: String? {
        guard case .failed = state else { return nil }
        if let sshFailure { return SSHTunnelFailure.agentText(sshFailure, connection: profile.name) }
        if signInFailure { return SignInFailure.agentText(connection: profile.name) }
        return fileFailure ? ConnectionFileFailure.agentText(connection: profile.name) : nil
    }
}
