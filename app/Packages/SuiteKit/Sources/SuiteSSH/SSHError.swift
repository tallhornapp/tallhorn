import CSSH2
import Darwin
import Foundation
import SuiteCore

/// Why an SSH tunnel could not be opened or stopped working.
public enum SSHError: Error, Sendable, Hashable {
    /// DNS has no address for the SSH host.
    case hostNotFound(host: String)
    /// The host answered but nothing listens on the SSH port.
    case connectionRefused(host: String, port: Int)
    /// No route to the host (offline, VPN down, firewall).
    case hostUnreachable(host: String)
    /// Connecting or authenticating took longer than `connectTimeout`.
    case timedOut(host: String)
    /// TCP connected, but the SSH handshake failed (not an SSH server, or no common algorithms).
    case handshakeFailed(detail: String)
    /// The server's key differs from the one the user trusted. Possibly an attack; never continue silently.
    case hostKeyMismatch(expected: String, actual: SSHHostKey)
    /// The verifier (usually the user) declined the server's key.
    case hostKeyRejected(SSHHostKey)
    /// The server rejected the credentials.
    case authenticationFailed(username: String)
    /// The server doesn't accept the chosen kind of credentials. `offered` lists what it does accept.
    case authenticationMethodUnavailable(offered: [String])
    /// The private key couldn't be read or decrypted (unsupported format, or wrong passphrase).
    case privateKeyUnreadable(detail: String)
    /// Couldn't listen on the local forwarding port.
    case localListenerFailed(port: Int, errno: Int32)
    /// An established session dropped (network change, server restart, keep-alive timeout).
    case connectionLost(detail: String)
    /// `stop()` or task cancellation ended the attempt.
    case cancelled
    /// Any other libssh2 failure, kept for diagnostics.
    case unexpected(code: Int32, detail: String)
}

extension SSHError {
    /// A user-presentable explanation with a next step. Raw details go under the disclosure only.
    public var problem: Problem {
        switch self {
        case .hostNotFound(let host):
            Problem(
                title: String(localized: "suite.sshError.cantFindSshHost", defaultValue: "Can't find SSH host \(host)"),
                message: String(
                    localized: "suite.sshError.theNameCouldntBe",
                    defaultValue: "The name couldn't be resolved to an address."),
                recoverySuggestion: String(
                    localized: "suite.sshError.checkTheHostName",
                    defaultValue: "Check the host name, your network, and any VPN you need."))
        case .connectionRefused(let host, let port):
            Problem(
                title: String(
                    localized: "suite.sshError.sshConnectionToRefused",
                    defaultValue: "SSH connection to \(host) refused"),
                message: String(
                    localized: "suite.sshError.nothingIsAcceptingSsh",
                    defaultValue: "Nothing is accepting SSH connections on port \(String(port))."),
                recoverySuggestion: String(
                    localized: "suite.sshError.checkTheSshPort",
                    defaultValue: "Check the SSH port and that the SSH server is running."))
        case .hostUnreachable(let host):
            Problem(
                title: String(
                    localized: "suite.sshError.cantReachSshHost", defaultValue: "Can't reach SSH host \(host)"),
                message: String(
                    localized: "suite.sshError.thereIsNoNetwork", defaultValue: "There is no network route to the host."
                ),
                recoverySuggestion: String(
                    localized: "suite.sshError.checkYourNetworkConnection",
                    defaultValue: "Check your network connection, VPN, and firewall."))
        case .timedOut(let host):
            Problem(
                title: String(
                    localized: "suite.sshError.sshConnectionToTimed",
                    defaultValue: "SSH connection to \(host) timed out"),
                message: String(
                    localized: "suite.sshError.theServerDidntRespond",
                    defaultValue: "The server didn't respond in time."),
                recoverySuggestion: String(
                    localized: "suite.sshError.checkTheHostAnd",
                    defaultValue: "Check the host and port, and whether a firewall or IP allow list blocks you."))
        case .handshakeFailed(let detail):
            Problem(
                title: String(localized: "suite.sshError.sshHandshakeFailed", defaultValue: "SSH handshake failed"),
                message: String(
                    localized: "suite.sshError.theServerIsntAn",
                    defaultValue:
                        "The server isn't an SSH server, or it has no encryption settings in common with this app."
                ),
                recoverySuggestion: String(
                    localized: "suite.sshError.checkThatThePort",
                    defaultValue: "Check that the port belongs to an SSH server."),
                details: detail)
        case .hostKeyMismatch(let expected, let actual):
            Problem(
                title: String(localized: "suite.sshError.sshHostKeyHas", defaultValue: "SSH host key has changed"),
                message: String(
                    localized:
                        "suite.sshError.theServerIdentifiedItself",
                    defaultValue:
                        "The server identified itself with a different key than before. Someone could be intercepting the connection."
                ),
                recoverySuggestion: String(
                    localized: "suite.sshError.onlyTrustTheNew",
                    defaultValue: "Only trust the new key if the server's administrator confirms it was replaced."),
                details: "expected \(expected), got \(actual.fingerprint) (\(actual.algorithm))")
        case .hostKeyRejected(let key):
            Problem(
                title: String(localized: "suite.sshError.sshHostKeyNot", defaultValue: "SSH host key not trusted"),
                message: String(
                    localized: "suite.sshError.theConnectionWasStopped",
                    defaultValue: "The connection was stopped because the server's key wasn't trusted."),
                details: "\(key.fingerprint) (\(key.algorithm))")
        case .authenticationFailed(let username):
            Problem(
                title: String(
                    localized: "suite.sshError.sshSignInAs", defaultValue: "SSH sign-in as \(username) failed"),
                message: String(
                    localized: "suite.sshError.theServerRejectedThe",
                    defaultValue: "The server rejected the password or key."),
                recoverySuggestion: String(
                    localized: "suite.sshError.checkTheUserName",
                    defaultValue: "Check the user name, and that the key is in the server's authorized_keys."))
        case .authenticationMethodUnavailable(let offered):
            Problem(
                title: String(
                    localized: "suite.sshError.sshServerDoesntAccept",
                    defaultValue: "SSH server doesn't accept this sign-in method"),
                message: String(
                    localized: "suite.sshError.chooseASignIn",
                    defaultValue: "Choose a sign-in method the server supports."),
                recoverySuggestion: offered.isEmpty
                    ? nil
                    : String(
                        localized: "suite.sshError.theServerAccepts",
                        defaultValue: "The server accepts: \(offered.joined(separator: ", ")).")
            )
        case .privateKeyUnreadable(let detail):
            Problem(
                title: String(
                    localized: "suite.sshError.cantReadTheSsh", defaultValue: "Can't read the SSH private key"),
                message: String(
                    localized: "suite.sshError.theKeyFileCouldnt",
                    defaultValue: "The key file couldn't be opened, or the passphrase is wrong."),
                recoverySuggestion: String(
                    localized: "suite.sshError.checkTheKeyFile", defaultValue: "Check the key file and its passphrase."),
                details: detail)
        case .localListenerFailed(let port, let code):
            Problem(
                title: String(
                    localized: "suite.sshError.cantOpenLocalPort",
                    defaultValue: "Can't open local port \(String(port)) for the SSH tunnel"),
                message: String(
                    localized: "suite.sshError.anotherAppMayBe", defaultValue: "Another app may be using it."),
                recoverySuggestion: String(
                    localized: "suite.sshError.chooseAnotherLocalPort",
                    defaultValue: "Choose another local port, or let a free one be picked automatically."),
                details: String(cString: strerror(code)))
        case .connectionLost(let detail):
            Problem(
                title: String(localized: "suite.sshError.sshConnectionLost", defaultValue: "SSH connection lost"),
                message: String(
                    localized: "suite.sshError.theTunnelToThe",
                    defaultValue: "The tunnel to the SSH server stopped working."),
                recoverySuggestion: String(
                    localized: "suite.sshError.checkYourNetworkThen",
                    defaultValue: "Check your network, then reconnect."),
                details: detail)
        case .cancelled:
            Problem(
                title: String(
                    localized: "suite.sshError.sshConnectionCancelled", defaultValue: "SSH connection cancelled"),
                message: String(
                    localized: "suite.sshError.theTunnelWasClosed",
                    defaultValue: "The tunnel was closed before it was ready."))
        case .unexpected(let code, let detail):
            Problem(
                title: String(localized: "suite.sshError.sshTunnelFailed", defaultValue: "SSH tunnel failed"),
                message: String(
                    localized: "suite.sshError.anUnexpectedSshError", defaultValue: "An unexpected SSH error occurred."),
                details: "libssh2 \(code): \(detail)")
        }
    }

    /// Maps a failed TCP connect (`errno`, or `ETIMEDOUT` for our own deadline) to a typed error.
    static func connectFailure(errno code: Int32, host: String, port: Int) -> SSHError {
        switch code {
        case ECONNREFUSED: .connectionRefused(host: host, port: port)
        case ETIMEDOUT: .timedOut(host: host)
        case EHOSTUNREACH, ENETUNREACH, ENETDOWN, EHOSTDOWN, EADDRNOTAVAIL: .hostUnreachable(host: host)
        default: .connectionLost(detail: String(cString: strerror(code)))
        }
    }

    /// Maps a `getaddrinfo` failure to a typed error.
    static func resolveFailure(status: Int32, host: String) -> SSHError {
        switch status {
        case EAI_NONAME, EAI_NODATA: .hostNotFound(host: host)
        case EAI_AGAIN: .hostUnreachable(host: host)
        default: .unexpected(code: status, detail: String(cString: gai_strerror(status)))
        }
    }

    /// The phase a libssh2 failure happened in; the same code means different things in different phases.
    enum Phase: Sendable {
        case handshake
        case authentication(username: String)
        case privateKey
        case forwarding
    }

    /// Maps a libssh2 error code (plus its message) to a typed error.
    static func libssh2(code: Int32, message: String, phase: Phase, host: String) -> SSHError {
        switch code {
        case LIBSSH2_ERROR_TIMEOUT, LIBSSH2_ERROR_SOCKET_TIMEOUT:
            return .timedOut(host: host)
        case LIBSSH2_ERROR_SOCKET_SEND, LIBSSH2_ERROR_SOCKET_RECV, LIBSSH2_ERROR_SOCKET_DISCONNECT,
            LIBSSH2_ERROR_BAD_SOCKET:
            if case .handshake = phase { return .handshakeFailed(detail: message) }
            return .connectionLost(detail: message)
        default:
            break
        }
        switch phase {
        case .handshake:
            return .handshakeFailed(detail: message)
        case .authentication(let username):
            switch code {
            case LIBSSH2_ERROR_AUTHENTICATION_FAILED, LIBSSH2_ERROR_PUBLICKEY_UNVERIFIED,
                LIBSSH2_ERROR_PASSWORD_EXPIRED:
                return .authenticationFailed(username: username)
            case LIBSSH2_ERROR_FILE, LIBSSH2_ERROR_KEYFILE_AUTH_FAILED, LIBSSH2_ERROR_METHOD_NOT_SUPPORTED:
                return .privateKeyUnreadable(detail: message)
            default:
                return .unexpected(code: code, detail: message)
            }
        case .privateKey:
            return .privateKeyUnreadable(detail: message)
        case .forwarding:
            return isSessionFatal(code) ? .connectionLost(detail: message) : .unexpected(code: code, detail: message)
        }
    }

    /// Codes after which the whole session is unusable (as opposed to one channel failing).
    static func isSessionFatal(_ code: Int32) -> Bool {
        switch code {
        case LIBSSH2_ERROR_SOCKET_SEND, LIBSSH2_ERROR_SOCKET_RECV, LIBSSH2_ERROR_SOCKET_DISCONNECT,
            LIBSSH2_ERROR_SOCKET_TIMEOUT, LIBSSH2_ERROR_TIMEOUT, LIBSSH2_ERROR_BAD_SOCKET, LIBSSH2_ERROR_DECRYPT,
            LIBSSH2_ERROR_ENCRYPT, LIBSSH2_ERROR_INVALID_MAC, LIBSSH2_ERROR_MAC_FAILURE, LIBSSH2_ERROR_KEX_FAILURE,
            LIBSSH2_ERROR_KEY_EXCHANGE_FAILURE, LIBSSH2_ERROR_PROTO, LIBSSH2_ERROR_ALLOC:
            true
        default:
            false
        }
    }
}
