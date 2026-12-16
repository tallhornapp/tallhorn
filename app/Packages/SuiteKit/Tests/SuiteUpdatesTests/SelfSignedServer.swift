import Foundation
import Network
import Security

/// An HTTPS server on 127.0.0.1 with a certificate it made for itself, which no Mac trusts.
final class SelfSignedServer: Sendable {
    struct CantStart: Error {
        let reason: String
    }

    private let listener: NWListener
    /// What each connection was sent, once it has ended.
    private let requests: AsyncStream<String>

    let url: URL

    init(answering body: String) async throws {
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, try Self.makeIdentity())
        let parameters = NWParameters(tls: tls)
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let (requests, sink) = AsyncStream<String>.makeStream()
        let answer = Data(
            "HTTP/1.1 200 OK\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)".utf8)
        listener.newConnectionHandler = { Self.serve($0, answer: answer, to: sink) }
        let (states, stateSink) = AsyncStream<NWListener.State>.makeStream()
        listener.stateUpdateHandler = { stateSink.yield($0) }
        listener.start(queue: .global())
        for await state in states {
            if case .ready = state { break }
            if case .failed(let error) = state { throw error }
        }
        guard let port = listener.port, let url = URL(string: "https://127.0.0.1:\(port.rawValue)/latest.json") else {
            throw CantStart(reason: "the listener has no port")
        }
        self.listener = listener
        self.requests = requests
        self.url = url
    }

    deinit { listener.cancel() }

    /// Waits for the next connection to end. What it was sent: nothing, when the client gave up during the handshake.
    func nextConnectionsRequest() async -> String? {
        for await request in requests { return request }
        return nil
    }

    /// The first read completes with a request, or with the handshake's failure.
    private static func serve(_ connection: NWConnection, answer: Data, to sink: AsyncStream<String>.Continuation) {
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { data, _, _, _ in
                    sink.yield(String(decoding: data ?? Data(), as: UTF8.self))
                    connection.send(
                        content: answer, completion: .contentProcessed { _ in connection.cancel() })
                }
            case .failed, .waiting:
                sink.yield("")
                connection.cancel()
            default: break
            }
        }
        connection.start(queue: .global())
    }

    /// A key and certificate from macOS's own `openssl`, kept in memory: the import never touches a keychain.
    private static func makeIdentity() throws -> sec_identity_t {
        let folder = FileManager.default.temporaryDirectory.appending(path: "self-signed-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try openssl(
            ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1", "-subj", "/CN=127.0.0.1"]
                + ["-keyout", "key.pem", "-out", "certificate.pem"], in: folder)
        try openssl(
            ["pkcs12", "-export", "-passout", "pass:test", "-inkey", "key.pem", "-in", "certificate.pem"]
                + ["-out", "identity.p12"], in: folder)
        let file = try Data(contentsOf: folder.appending(path: "identity.p12"))
        let options: [CFString: Any] = [kSecImportExportPassphrase: "test", kSecImportToMemoryOnly: true]
        var items: CFArray?
        let status = SecPKCS12Import(file as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess, let item = (items as? [[CFString: Any]])?.first,
            let found = item[kSecImportItemIdentity] as CFTypeRef?, CFGetTypeID(found) == SecIdentityGetTypeID(),
            let identity = sec_identity_create(found as! SecIdentity)  // checked on the line above
        else { throw CantStart(reason: "the certificate can't be imported (\(status))") }
        return identity
    }

    private static func openssl(_ arguments: [String], in folder: URL) throws {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/openssl")
        process.arguments = arguments
        process.currentDirectoryURL = folder
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CantStart(reason: "openssl \(arguments[0]) failed") }
    }
}

/// A client that takes any server's word for who it is.
final class TrustsAnyone: NSObject, URLSessionDelegate {
    func urlSession(
        _ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        completionHandler(.useCredential, challenge.protectionSpace.serverTrust.map(URLCredential.init(trust:)))
    }
}

/// `URLAuthenticationChallenge` wants a sender, which a session's delegate never uses.
final class NoSender: NSObject, URLAuthenticationChallengeSender {
    func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) {}
    func continueWithoutCredential(for challenge: URLAuthenticationChallenge) {}
    func cancel(_ challenge: URLAuthenticationChallenge) {}
}
