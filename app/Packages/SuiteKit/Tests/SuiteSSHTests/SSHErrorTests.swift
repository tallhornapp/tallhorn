import Darwin
import Foundation
import SuiteTestSupport
import Testing

@testable import SuiteSSH

private let hostKey = SSHHostKey(blob: Data([0, 0, 0, 11] + Array("ssh-ed25519".utf8) + [1, 2, 3]))

@Test(
    "every error explains itself without raw codes in the headline", .timeLimit(.minutes(1)),
    arguments: [
        SSHError.hostNotFound(host: "bastion"), .connectionRefused(host: "bastion", port: 2222),
        .hostUnreachable(host: "bastion"), .timedOut(host: "bastion"), .handshakeFailed(detail: "banner"),
        .hostKeyMismatch(expected: "SHA256:old", actual: hostKey), .hostKeyRejected(hostKey),
        .authenticationFailed(username: "deploy"), .authenticationMethodUnavailable(offered: ["publickey"]),
        .authenticationMethodUnavailable(offered: []), .privateKeyUnreadable(detail: "bad"),
        .localListenerFailed(port: 27017, errno: EADDRINUSE), .connectionLost(detail: "reset"), .cancelled,
        .unexpected(code: -99, detail: "odd"),
    ])
func errorProblems(error: SSHError) {
    let problem = error.problem
    #expect(!problem.title.isEmpty)
    #expect(!problem.message.isEmpty)
    #expect(!problem.title.contains("libssh2"))
}

@Test(
    "SuiteKit's SSH messages don't name an app", .timeLimit(.minutes(1)),
    arguments: [
        SSHError.handshakeFailed(detail: "banner"), .localListenerFailed(port: 27017, errno: EADDRINUSE),
        .hostNotFound(host: "h"), .connectionRefused(host: "h", port: 22), .hostUnreachable(host: "h"),
        .timedOut(host: "h"), .hostKeyMismatch(expected: "SHA256:old", actual: hostKey), .hostKeyRejected(hostKey),
        .authenticationFailed(username: "u"), .authenticationMethodUnavailable(offered: ["publickey"]),
        .privateKeyUnreadable(detail: "bad"), .connectionLost(detail: "reset"), .cancelled,
        .unexpected(code: -1, detail: "odd"),
    ])
func errorsNameNoApp(error: SSHError) {
    let problem = error.problem
    for text in [problem.title, problem.message, problem.recoverySuggestion ?? ""] {
        #expect(!text.contains("Tallhorn"), "\(text)")
    }
}

@Test("problems carry the useful specifics", .spec("CONN-16"), .timeLimit(.minutes(1)))
func errorProblemSpecifics() {
    #expect(SSHError.hostNotFound(host: "bastion.example").problem.title.contains("bastion.example"))
    #expect(SSHError.connectionRefused(host: "h", port: 2222).problem.message.contains("2222"))
    #expect(SSHError.authenticationFailed(username: "deploy").problem.title.contains("deploy"))
    let mismatch = SSHError.hostKeyMismatch(expected: "SHA256:old", actual: hostKey).problem
    #expect(mismatch.details?.contains("SHA256:old") == true)
    #expect(mismatch.details?.contains(hostKey.fingerprint) == true)
    #expect(mismatch.details?.contains("ssh-ed25519") == true)
    #expect(
        SSHError.authenticationMethodUnavailable(offered: ["publickey", "keyboard-interactive"]).problem
            .recoverySuggestion?.contains("publickey, keyboard-interactive") == true)
    #expect(SSHError.authenticationMethodUnavailable(offered: []).problem.recoverySuggestion == nil)
    #expect(SSHError.localListenerFailed(port: 1, errno: EADDRINUSE).problem.details == "Address already in use")
    #expect(SSHError.unexpected(code: -5, detail: "kex").problem.details == "libssh2 -5: kex")
}

@Test("connect errno values map to typed errors", .spec("CONN-16"), .timeLimit(.minutes(1)))
func errorConnectMapping() {
    #expect(
        SSHError.connectFailure(errno: ECONNREFUSED, host: "h", port: 22) == .connectionRefused(host: "h", port: 22))
    #expect(SSHError.connectFailure(errno: ETIMEDOUT, host: "h", port: 22) == .timedOut(host: "h"))
    for code in [EHOSTUNREACH, ENETUNREACH, ENETDOWN, EHOSTDOWN, EADDRNOTAVAIL] {
        #expect(SSHError.connectFailure(errno: code, host: "h", port: 22) == .hostUnreachable(host: "h"))
    }
    #expect(
        SSHError.connectFailure(errno: EPERM, host: "h", port: 22) == .connectionLost(detail: "Operation not permitted")
    )
}

@Test("resolver failures map to typed errors", .timeLimit(.minutes(1)))
func errorResolveMapping() {
    #expect(SSHError.resolveFailure(status: EAI_NONAME, host: "h") == .hostNotFound(host: "h"))
    #expect(SSHError.resolveFailure(status: EAI_NODATA, host: "h") == .hostNotFound(host: "h"))
    #expect(SSHError.resolveFailure(status: EAI_AGAIN, host: "h") == .hostUnreachable(host: "h"))
    guard case .unexpected(let code, let detail) = SSHError.resolveFailure(status: EAI_FAIL, host: "h") else {
        Issue.record("expected .unexpected")
        return
    }
    #expect(code == EAI_FAIL)
    #expect(!detail.isEmpty)
}

// libssh2 error codes (libssh2.h), spelled out so the tests don't depend on the C module.
private enum Code {
    static let socketSend: Int32 = -7
    static let timeout: Int32 = -9
    static let socketDisconnect: Int32 = -13
    static let proto: Int32 = -14
    static let file: Int32 = -16
    static let authenticationFailed: Int32 = -18
    static let publicKeyUnverified: Int32 = -19
    static let channelFailure: Int32 = -21
    static let socketTimeout: Int32 = -30
    static let methodNotSupported: Int32 = -33
    static let socketRecv: Int32 = -43
    static let keyfileAuthFailed: Int32 = -48
    static let eagain: Int32 = -37
}

@Test("libssh2 codes map by phase", .spec("CONN-16"), .timeLimit(.minutes(1)))
func errorLibSSH2Mapping() {
    func map(_ code: Int32, _ phase: SSHError.Phase) -> SSHError {
        SSHError.libssh2(code: code, message: "m", phase: phase, host: "h")
    }
    let auth = SSHError.Phase.authentication(username: "u")
    #expect(map(Code.timeout, .handshake) == .timedOut(host: "h"))
    #expect(map(Code.socketTimeout, auth) == .timedOut(host: "h"))
    #expect(map(Code.socketDisconnect, .handshake) == .handshakeFailed(detail: "m"))
    #expect(map(Code.socketRecv, auth) == .connectionLost(detail: "m"))
    #expect(map(Code.proto, .handshake) == .handshakeFailed(detail: "m"))
    #expect(map(Code.authenticationFailed, auth) == .authenticationFailed(username: "u"))
    #expect(map(Code.publicKeyUnverified, auth) == .authenticationFailed(username: "u"))
    #expect(map(Code.file, auth) == .privateKeyUnreadable(detail: "m"))
    #expect(map(Code.keyfileAuthFailed, auth) == .privateKeyUnreadable(detail: "m"))
    #expect(map(Code.methodNotSupported, auth) == .privateKeyUnreadable(detail: "m"))
    #expect(map(Code.channelFailure, auth) == .unexpected(code: Code.channelFailure, detail: "m"))
    #expect(map(Code.proto, .privateKey) == .privateKeyUnreadable(detail: "m"))
    #expect(map(Code.socketSend, .forwarding) == .connectionLost(detail: "m"))
    #expect(map(Code.proto, .forwarding) == .connectionLost(detail: "m"))
    #expect(map(Code.channelFailure, .forwarding) == .unexpected(code: Code.channelFailure, detail: "m"))
}

@Test("only transport-level codes are fatal for the whole session", .timeLimit(.minutes(1)))
func errorFatality() {
    for code in [Code.socketSend, Code.socketRecv, Code.socketDisconnect, Code.timeout, Code.proto] {
        #expect(SSHError.isSessionFatal(code))
    }
    for code in [Code.channelFailure, Code.authenticationFailed, Code.file, Code.eagain] {
        #expect(!SSHError.isSessionFatal(code))
    }
}

@Test("a key file that can't be read is reported as an unreadable key", .timeLimit(.minutes(1)))
func errorKeyFile() throws {
    let missing = URL(fileURLWithPath: "/nonexistent/\(UUID().uuidString)")
    #expect(throws: SSHError.self) { try SSHTunnelEngine.load(.file(missing)) }
    do {
        _ = try SSHTunnelEngine.load(.file(missing))
    } catch {
        guard case .privateKeyUnreadable = error else {
            Issue.record("unexpected \(error)")
            return
        }
    }
    #expect(try SSHTunnelEngine.load(.contents(Data([1, 2]))) == Data([1, 2]))
}
