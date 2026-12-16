import Foundation
import Synchronization
import os

/// Reads the newest release from a small JSON file on the web.
///
/// A check says nothing about the person, their Mac or their copy of the app. It's one GET with three fixed headers, on
/// a session of its own that keeps no cookies, cache or passwords, and it never signs in, even when a server asks.
/// Every address is `https`, the ones it's forwarded to included.
public struct HTTPLatestReleaseClient: LatestReleaseClient {
    private static let logger = Logger(subsystem: "com.suite.updates", category: "check")
    private static let maximumBytes = 16_384

    private let url: URL
    private let userAgent: String
    private let allowsPlainLoopback: Bool
    private let timeout: Duration

    /// `userAgent` is sent as it is, so leave versions out of it. Throws `.insecureAddress` unless `url` is `https`.
    public init(url: URL, userAgent: String) throws(UpdateCheckError) {
        try self.init(url: url, userAgent: userAgent, allowsPlainLoopback: false, timeout: .seconds(15))
    }

    /// For tests, whose server is on this Mac: `allowsPlainLoopback` also lets `http://127.0.0.1` through, as the first
    /// address and as a forward. `timeout` covers the whole check, forwards included.
    package init(
        url: URL, userAgent: String, allowsPlainLoopback: Bool, timeout: Duration
    ) throws(UpdateCheckError) {
        self.url = url
        self.userAgent = userAgent
        self.allowsPlainLoopback = allowsPlainLoopback
        self.timeout = timeout
        guard allows(url) else { throw .insecureAddress }
    }

    public func latest() async throws(UpdateCheckError) -> LatestRelease {
        let rules = CheckRules(client: self)
        let session = URLSession(configuration: configuration, delegate: rules, delegateQueue: nil)
        // Closes the connection when the check is cancelled, or stops with more bytes still coming.
        defer { session.invalidateAndCancel() }
        do {
            return try await LatestRelease(json: download(in: session, under: rules))
        } catch {
            // Cancelling can surface as any error, or as an answer cut short.
            if Task.isCancelled { throw .cancelled }
            let code = (error as? URLError)?.errorCode ?? 0
            let cause =
                rules.refusal ?? error as? UpdateCheckError
                ?? (code == URLError.timedOut.rawValue ? .timedOut : .unreachable)
            Self.logger.error(
                "check failed: \(String(describing: cause), privacy: .public) (URL error \(code, privacy: .public))")
            throw cause
        }
    }

    private func download(in session: URLSession, under rules: CheckRules) async throws -> Data {
        let (bytes, response) = try await session.bytes(for: request(to: url))
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard rules.refusal == nil, status == 200 else {
            // A session lives on, with its connection, until its answer is read: cancel the answer, then read it.
            bytes.task.cancel()
            _ = try? await bytes.first { _ in true }
            throw rules.refusal ?? UpdateCheckError.status(status)
        }

        var body = Data()
        for try await byte in bytes {
            guard body.count < Self.maximumBytes else { throw UpdateCheckError.tooLarge }
            body.append(byte)
        }
        return body
    }

    private var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        // The resource limit covers the whole check; the request limit starts again whenever data arrives.
        configuration.timeoutIntervalForResource = timeout / .seconds(1)
        configuration.timeoutIntervalForRequest = timeout / .seconds(1)
        return configuration
    }

    fileprivate func allows(_ url: URL) -> Bool {
        switch url.scheme?.lowercased() {
        case "https": true
        case "http": allowsPlainLoopback && url.host() == "127.0.0.1"
        default: false
        }
    }

    fileprivate func request(to url: URL) -> URLRequest {
        // The system would send a name and password in an address to a server that asks for them.
        var address = URLComponents(url: url, resolvingAgainstBaseURL: true)
        address?.user = nil
        address?.password = nil
        var request = URLRequest(url: address?.url ?? url)
        // Without the first and the last of these, the system sends the macOS build and the Mac's languages.
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("en", forHTTPHeaderField: "Accept-Language")
        return request
    }
}

/// Decides where one check may go and what it may answer, and remembers why it stopped it.
package final class CheckRules: NSObject, URLSessionTaskDelegate {
    private static let maximumForwards = 5

    private struct State {
        var forwards = 0
        var refusal: UpdateCheckError?
    }

    private let client: HTTPLatestReleaseClient
    private let state = Mutex(State())

    package init(client: HTTPLatestReleaseClient) { self.client = client }

    /// Why the check was stopped, or nil when it wasn't.
    package var refusal: UpdateCheckError? { state.withLock { $0.refusal } }

    /// A refused forward's address is never contacted. With a completion handler, because the `async` form of this
    /// method crashes the Swift 6.4 compiler.
    package func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        let next = newRequest.url.flatMap { client.allows($0) ? $0 : nil }
        let refusal = state.withLock { state in
            state.forwards += 1
            if state.forwards > Self.maximumForwards {
                state.refusal = .tooManyForwards
            } else if next == nil {
                state.refusal = .insecureAddress
            }
            return state.refusal
        }
        // A request of our own, so nothing the system or the last server added goes along.
        completionHandler(refusal == nil ? next.map(client.request) : nil)
    }

    /// Any other way to turn a sign-in down sends the request a second time, and the default one may answer with the
    /// person's Kerberos ticket.
    package func urlSession(
        _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let space = challenge.protectionSpace
        guard !space.isProxy(), let answer = challenge.failureResponse as? HTTPURLResponse else {
            // Judging the server's certificate and signing in to the Mac's own proxy are the system's. Sending a
            // certificate of the person's is nobody's: go on without one.
            let asksForCertificate = space.authenticationMethod == NSURLAuthenticationMethodClientCertificate
            completionHandler(asksForCertificate ? .rejectProtectionSpace : .performDefaultHandling, nil)
            return
        }
        state.withLock { $0.refusal = .status(answer.statusCode) }
        completionHandler(.cancelAuthenticationChallenge, nil)
    }
}
