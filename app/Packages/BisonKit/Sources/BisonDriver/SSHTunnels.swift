import BisonDomain
import Darwin
import Foundation
import SuiteCore
import SuiteSSH
import Synchronization
import os

/// Opens connections' SSH tunnels with the built-in libssh2 client (CONN-16, ADR 0016) and keeps them up.
///
/// Each tunnel listens on its own `SSHLocalListener` for its whole life. When the SSH connection drops, a replacement
/// starts on the same port after a backoff, so the MongoDB pool behind it reconnects by itself and no other local
/// process can take the port meanwhile (ARCHITECTURE §4.4). A replacement must present the key trusted when the tunnel
/// opened; any other key fails closed.
public struct LiveSSHTunnels: SSHTunnelOpener {
    public typealias MakeTransport = @Sendable (SSHTunnelConfiguration) -> any SSHTransport

    let makeTransport: MakeTransport
    let clock: any Clock<Duration>
    /// The wait before each restart; after the last one fails, the tunnel gives up.
    let retryDelays: [Duration]
    /// What `~` means in a config file's paths: the real home folder, not the sandbox container.
    let homeDirectory: String?

    public static let standardRetryDelays: [Duration] = [
        .seconds(1), .seconds(2), .seconds(5), .seconds(10), .seconds(30), .seconds(30),
    ]

    public init(
        makeTransport: @escaping MakeTransport = { SSHTunnel(configuration: $0) },
        clock: any Clock<Duration> = ContinuousClock(), retryDelays: [Duration] = Self.standardRetryDelays,
        homeDirectory: String? = Self.userHomeDirectory
    ) {
        self.makeTransport = makeTransport
        self.clock = clock
        self.retryDelays = retryDelays
        self.homeDirectory = homeDirectory
    }

    /// The user's home folder from the password database: inside the App Sandbox `NSHomeDirectory()` is the
    /// container instead.
    public static var userHomeDirectory: String? {
        UserHomeDirectory.path
    }

    public func open(_ request: SSHTunnelRequest, report: @escaping @Sendable (ConnectionTestStep) -> Void)
        async throws -> any SSHTunnelSession
    {
        let started = ContinuousClock.now
        report(ConnectionTestStep(.sshServer, .running))
        let endpoint: SSHEndpoint
        let listener: SSHLocalListener
        do {
            endpoint = try await Self.endpoint(for: request.settings, homeDirectory: homeDirectory)
            listener = try Self.listener()
        } catch {
            report(ConnectionTestStep(.sshServer, .failed(error), duration: ContinuousClock.now - started))
            ConnectionTestStep.notReached(after: .sshServer).forEach(report)
            throw error
        }
        let asked = AskedFlag()
        let verifier = SSHHostKeyVerifier { key in
            // The handshake is done: the server answered and showed this key, which no one trusted yet.
            report(ConnectionTestStep(.sshServer, .passed(endpoint.display), duration: ContinuousClock.now - started))
            report(ConnectionTestStep(.sshHostKey, .running))
            asked.set()
            return await request.trust(endpoint.record(key))
        }
        let trusted = request.settings.trustedHostKey.flatMap {
            $0.isFor(host: endpoint.host, port: endpoint.port) ? $0.fingerprint : nil
        }
        var configuration = SSHTunnelConfiguration(
            host: endpoint.host, port: endpoint.port, username: endpoint.username,
            authentication: Self.authentication(request), hostKeyPolicy: .verify(verifier, previous: trusted),
            targetHost: request.target.host, targetPort: request.target.port, listener: listener)
        let transport = makeTransport(configuration)
        let updates = transport.stateUpdates()  // before start(), so no step is missed
        let watcher = Task {
            await Self.reportSteps(
                updates, endpoint: endpoint, asked: { asked.value }, started: started, report: report)
        }
        let port: Int
        do {
            port = try await transport.start()
        } catch {
            // A cancelled start returns while the engine may still be closing: it's done with the listener only once
            // stopped. Waited for from a task of its own, since this one may be the cancelled one.
            await Task { await transport.stop() }.value
            let progress = await watcher.value
            listener.close()
            if Task.isCancelled { throw CancellationError() }
            let problem = Self.problem(for: error)
            let step = Self.failedStep(for: error, signingIn: progress.signingIn)
            Self.passedSteps(before: step, progress: progress, askedAboutKey: asked.value, endpoint: endpoint)
                .forEach(report)
            report(ConnectionTestStep(step, .failed(problem), duration: ContinuousClock.now - progress.stepStarted))
            ConnectionTestStep.notReached(after: step).forEach(report)
            throw problem
        }
        let progress = await watcher.value
        report(
            ConnectionTestStep(
                .sshTunnel, .passed("127.0.0.1:\(port) → \(request.target.display)"),
                duration: ContinuousClock.now - progress.stepStarted))
        // The key is known now: restarts must present it, and are never asked about another.
        let hostKey =
            progress.hostKey
            ?? SSHHostKeyRecord(host: endpoint.host, port: endpoint.port, algorithm: "", fingerprint: "")
        configuration.hostKeyPolicy = .requireFingerprint(hostKey.fingerprint)
        return ManagedSSHTunnel(
            localPort: port, hostKey: hostKey, listener: listener, configuration: configuration, running: transport,
            makeTransport: makeTransport, clock: clock, retryDelays: retryDelays)
    }

    private static func listener() throws(Problem) -> SSHLocalListener {
        do {
            return try SSHLocalListener()
        } catch {
            throw problem(for: error)
        }
    }

    static func authentication(_ request: SSHTunnelRequest) -> SSHAuthentication {
        switch request.settings.authentication {
        case .password:
            return .password(request.secret ?? "")
        case .privateKey:
            let passphrase = request.secret.flatMap { $0.isEmpty ? nil : $0 }
            return .privateKey(.file(URL(fileURLWithPath: request.settings.keyFilePath ?? "")), passphrase: passphrase)
        }
    }

    // MARK: Steps

    /// How far a tunnel got, for the step a failure belongs to.
    struct Progress: Sendable {
        var signingIn = false
        var hostKey: SSHHostKeyRecord?
        /// When the tunnel started opening, and when its current step started.
        var started: ContinuousClock.Instant
        var stepStarted: ContinuousClock.Instant
    }

    /// Reports the steps a tunnel passes, from its states, until it's ready or has ended.
    static func reportSteps(
        _ updates: AsyncStream<SSHTunnelState>, endpoint: SSHEndpoint, asked: @Sendable () -> Bool,
        started: ContinuousClock.Instant, report: @Sendable (ConnectionTestStep) -> Void
    ) async -> Progress {
        var progress = Progress(started: started, stepStarted: started)
        for await state in updates {
            switch state {
            case .authenticating(let key):
                let record = endpoint.record(key)
                if !asked() {
                    report(
                        ConnectionTestStep(
                            .sshServer, .passed(endpoint.display), duration: ContinuousClock.now - started))
                }
                report(ConnectionTestStep(.sshHostKey, .passed(hostKeyDetail(record, askedNow: asked()))))
                report(ConnectionTestStep(.sshSignIn, .running))
                progress.signingIn = true
                progress.hostKey = record
                progress.stepStarted = .now
            case .ready(_, let key):
                progress.hostKey = endpoint.record(key)
                report(
                    ConnectionTestStep(
                        .sshSignIn, .passed(signInDetail(endpoint)),
                        duration: ContinuousClock.now - progress.stepStarted))
                report(ConnectionTestStep(.sshTunnel, .running))
                progress.stepStarted = .now
                return progress
            case .failed, .closed:
                return progress
            case .idle, .connecting:
                continue
            }
        }
        return progress
    }

    /// The step a failure belongs to: the host key, signing in or forwarding, or else reaching the server.
    static func failedStep(for error: SSHError, signingIn: Bool) -> ConnectionTestStep.Kind {
        switch error {
        case .hostKeyMismatch, .hostKeyRejected: .sshHostKey
        case .localListenerFailed: .sshTunnel
        default: signingIn ? .sshSignIn : .sshServer
        }
    }

    /// The steps before `failed` that the tunnel got through but that weren't reported as passed, so that none is
    /// left running: a changed host key fails before anyone is asked or signing in starts (the server answered, so
    /// its step passed), and a listener the tunnel can't use fails once it has signed in.
    static func passedSteps(
        before failed: ConnectionTestStep.Kind, progress: Progress, askedAboutKey: Bool, endpoint: SSHEndpoint
    ) -> [ConnectionTestStep] {
        var steps: [ConnectionTestStep] = []
        if failed != .sshServer, !askedAboutKey, !progress.signingIn {
            steps.append(
                ConnectionTestStep(
                    .sshServer, .passed(endpoint.display), duration: ContinuousClock.now - progress.started))
        }
        if failed == .sshTunnel, progress.signingIn {
            steps.append(
                ConnectionTestStep(
                    .sshSignIn, .passed(signInDetail(endpoint)), duration: ContinuousClock.now - progress.stepStarted))
        }
        return steps
    }

    static func hostKeyDetail(_ key: SSHHostKeyRecord, askedNow: Bool) -> String {
        askedNow
            ? String(
                localized: "sshTunnels.hostKeyTrustedNow",
                defaultValue: "\(key.keyType) \(key.fingerprint), trusted just now")
            : String(
                localized: "sshTunnels.hostKeyMatches",
                defaultValue: "\(key.keyType) \(key.fingerprint), the key trusted before")
    }

    static func signInDetail(_ endpoint: SSHEndpoint) -> String {
        String(localized: "sshTunnels.signedInAs", defaultValue: "Signed in as \(endpoint.username)")
    }

    // MARK: Errors

    /// What the user reads: SuiteSSH's explanation, with Bison's own next step where the generic one isn't enough.
    static func problem(for error: SSHError) -> Problem {
        var problem = error.problem
        switch error {
        case .hostKeyMismatch:
            problem.recoverySuggestion = String(
                localized: "sshTunnels.hostKeyChangedNextStep",
                defaultValue:
                    "Only if the server's administrator confirms the key was replaced: remove the trusted key in Edit Connection ▸ SSH, then connect again to check the new one."
            )
        case .privateKeyUnreadable:
            problem.recoverySuggestion = String(
                localized: "sshTunnels.checkKeyFile",
                defaultValue: "Check the key file and its passphrase in Edit Connection ▸ SSH.")
        default:
            break
        }
        return problem
    }

    /// Whether a dropped tunnel may come back by trying again: not when the server's key or the credentials are wrong.
    static func isRetryable(_ error: SSHError) -> Bool {
        switch error {
        case .connectionLost, .timedOut, .hostUnreachable, .hostNotFound, .connectionRefused, .handshakeFailed,
            .unexpected:
            true
        case .hostKeyMismatch, .hostKeyRejected, .authenticationFailed, .authenticationMethodUnavailable,
            .privateKeyUnreadable, .localListenerFailed, .cancelled:
            false
        }
    }

    // MARK: Endpoint

    /// The SSH server to connect to: the settings, with a config file's alias resolved (blocking file read).
    @concurrent
    static func endpoint(for settings: SSHSettings, homeDirectory: String?) async throws(Problem) -> SSHEndpoint {
        var host = settings.host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else { throw incomplete(missingHost) }
        var port = settings.port
        var username = settings.username.trimmingCharacters(in: .whitespacesAndNewlines)
        if let path = settings.configFilePath {
            let entry = SSHConfigFile(parsing: try readConfig(at: path))
                .resolve(host, homeDirectory: homeDirectory, localUser: NSUserName())
            if entry.requiresProxy { throw proxyProblem(alias: host) }
            host = entry.hostName
            port = port ?? entry.port
            if username.isEmpty { username = entry.user ?? "" }
        }
        guard !username.isEmpty else { throw incomplete(missingUser) }
        if settings.authentication == .privateKey, settings.keyFilePath?.isEmpty != false {
            throw incomplete(missingKey)
        }
        return SSHEndpoint(host: host, port: port ?? SSHSettings.defaultPort, username: username)
    }

    /// A config file is a few KB of text; anything else isn't one.
    static let maxConfigBytes = 256 * 1024

    private static func readConfig(at path: String) throws(Problem) -> String {
        let url = URL(fileURLWithPath: path)
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        guard size <= maxConfigBytes, let data = try? Data(contentsOf: url),
            let text = String(data: data, encoding: .utf8)
        else {
            throw Problem(
                title: String(
                    localized: "sshTunnels.configUnreadable",
                    defaultValue: "Tallhorn can't read the SSH config file “\((path as NSString).lastPathComponent)”"),
                message: String(
                    localized: "sshTunnels.configUnreadableMessage",
                    defaultValue: "It must be a text file Tallhorn may open."),
                recoverySuggestion: String(
                    localized: "sshTunnels.chooseConfigAgain",
                    defaultValue: "Choose the SSH config file again in Edit Connection ▸ SSH."),
                details: path)
        }
        return text
    }

    private static func proxyProblem(alias: String) -> Problem {
        Problem(
            title: String(
                localized: "sshTunnels.needsProxy", defaultValue: "“\(alias)” is reached through another server"),
            message: String(
                localized: "sshTunnels.needsProxyMessage",
                defaultValue:
                    "Its entry in the SSH config uses ProxyJump or ProxyCommand, which the macOS app sandbox doesn't let Tallhorn run."
            ),
            recoverySuggestion: String(
                localized: "sshTunnels.needsProxyNextStep",
                defaultValue: "Connect to a server Tallhorn can reach directly, or enter that server's details instead."
            ))
    }

    private static var missingHost: String {
        String(localized: "sshTunnels.enterHost", defaultValue: "Enter the SSH server's host name.")
    }
    private static var missingUser: String {
        String(localized: "sshTunnels.enterUser", defaultValue: "Enter the SSH user name.")
    }
    private static var missingKey: String {
        String(localized: "sshTunnels.chooseKey", defaultValue: "Choose the private key file.")
    }

    private static func incomplete(_ what: String) -> Problem {
        Problem(
            title: String(localized: "sshTunnels.settingsIncomplete", defaultValue: "The SSH settings are incomplete"),
            message: what,
            recoverySuggestion: String(
                localized: "sshTunnels.completeInEditor", defaultValue: "Complete them in Edit Connection ▸ SSH."))
    }
}

/// Whether the user was asked about the host key (a first connection) rather than it matching the trusted one.
final class AskedFlag: Sendable {
    private let state = Mutex(false)
    var value: Bool { state.withLock { $0 } }
    func set() { state.withLock { $0 = true } }
}

/// The SSH server a tunnel connects to, after any config alias.
struct SSHEndpoint: Sendable, Hashable {
    var host: String
    var port: Int
    var username: String

    var display: String { host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)" }

    func record(_ key: SSHHostKey) -> SSHHostKeyRecord {
        SSHHostKeyRecord(host: host, port: port, algorithm: key.algorithm, fingerprint: key.fingerprint)
    }
}

/// One open tunnel and its restarts (see `LiveSSHTunnels`). Call `stop()` when done: until then it keeps its port and
/// restarts after a drop.
final class ManagedSSHTunnel: SSHTunnelSession {
    let localPort: Int
    let hostKey: SSHHostKeyRecord
    private let listener: SSHLocalListener
    /// For restarts: the same server, credentials and listener, requiring the key trusted at first.
    private let configuration: SSHTunnelConfiguration
    private let makeTransport: LiveSSHTunnels.MakeTransport
    private let clock: any Clock<Duration>
    private let retryDelays: [Duration]
    private let state: Mutex<State>
    private static let logger = Logger(subsystem: "app.tallhorn.driver", category: "ssh")

    /// How long a tunnel must stay up for its next drop to start the retry delays over. Until then restarts count
    /// toward them, so a tunnel that keeps dropping right after coming back (a MongoDB host that stops answering
    /// makes SSH give up on the whole session) ends `failed` instead of restarting forever.
    static let stableUptime: Duration = .seconds(60)

    private struct State {
        var status = SSHTunnelStatus.up
        var transport: (any SSHTransport)?
        var subscribers: [UUID: AsyncStream<SSHTunnelStatus>.Continuation] = [:]
        var isStopped = false
        var supervisor: Task<Void, Never>?
        /// The one stop, which every `stop()` waits for.
        var stopping: Task<Void, Never>?
    }

    init(
        localPort: Int, hostKey: SSHHostKeyRecord, listener: SSHLocalListener, configuration: SSHTunnelConfiguration,
        running transport: any SSHTransport, makeTransport: @escaping LiveSSHTunnels.MakeTransport,
        clock: any Clock<Duration>, retryDelays: [Duration]
    ) {
        self.localPort = localPort
        self.hostKey = hostKey
        self.listener = listener
        self.configuration = configuration
        self.makeTransport = makeTransport
        self.clock = clock
        self.retryDelays = retryDelays
        state = Mutex(State(transport: transport))
        let uptime = Self.stopwatch(clock)  // it's up from now, not from when the supervisor first runs
        let supervisor = Task { await self.supervise(transport, uptime: uptime) }
        state.withLock { $0.supervisor = supervisor }
    }

    func statusUpdates() -> AsyncStream<SSHTunnelStatus> {
        let (stream, continuation) = AsyncStream<SSHTunnelStatus>.makeStream(bufferingPolicy: .unbounded)
        let id = UUID()
        continuation.onTermination = { [weak self] _ in
            _ = self?.state.withLock { $0.subscribers.removeValue(forKey: id) }
        }
        let ended = state.withLock { state in
            continuation.yield(state.status)
            let ended = state.isStopped || state.status.isFinal
            if !ended { state.subscribers[id] = continuation }
            return ended
        }
        if ended { continuation.finish() }
        return stream
    }

    func stop() async {
        let stopping = state.withLock { state in
            if let stopping = state.stopping { return stopping }
            state.isStopped = true
            defer { state.transport = nil }
            let stopping = Task { [transport = state.transport, supervisor = state.supervisor] in
                await self.finishStopping(transport, supervisor: supervisor)
            }
            state.stopping = stopping
            return stopping
        }
        // Waiting for the one stop instead of stopping here: neither a caller whose task is cancelled (a connection
        // attempt being abandoned) nor a second caller may return, and go on to free the port's file access or open
        // another tunnel, while the transport still runs.
        await stopping.value
    }

    private func finishStopping(_ transport: (any SSHTransport)?, supervisor: Task<Void, Never>?) async {
        supervisor?.cancel()
        await transport?.stop()
        await supervisor?.value
        // Only now, with no tunnel left on it: the caller closed what connects through the port first.
        listener.close()
        let subscribers = state.withLock { state in
            defer { state.subscribers.removeAll() }
            return Array(state.subscribers.values)
        }
        for subscriber in subscribers { subscriber.finish() }
    }

    // MARK: Restarts

    /// Restarts each drop, counting restarts until the tunnel stays up for `stableUptime`.
    private func supervise(_ first: any SSHTransport, uptime upFirst: @escaping @Sendable () -> Duration) async {
        var running = first
        var uptime = upFirst
        var attempts = 0
        while let error = await Self.failure(of: running) {
            Self.logger.error("SSH tunnel dropped: \(String(describing: error), privacy: .private)")
            if uptime() >= Self.stableUptime { attempts = 0 }
            guard let next = await restart(after: error, attempts: &attempts) else { return }
            running = next
            uptime = Self.stopwatch(clock)
            publish(.up)
        }
    }

    /// How much time has passed on `clock` since this call, each time it's read.
    private static func stopwatch(_ clock: any Clock<Duration>) -> @Sendable () -> Duration {
        // Two instants of an `any Clock` can't be compared: open it once, to its own instant type.
        func start<C: Clock<Duration>>(_ clock: C) -> @Sendable () -> Duration {
            let start = clock.now
            return { start.duration(to: clock.now) }
        }
        return start(clock)
    }

    /// Starts replacements after the backoff until one is up (returned), the failure isn't one to retry, the attempts
    /// run out, or the tunnel is stopped (nil). `attempts` counts those already made since the tunnel last stayed up.
    private func restart(after error: SSHError, attempts: inout Int) async -> (any SSHTransport)? {
        var lastError = error
        while attempts < retryDelays.count {
            guard LiveSSHTunnels.isRetryable(lastError) else { break }
            let delay = retryDelays[attempts]
            attempts += 1
            publish(.reconnecting(attempt: attempts, problem: LiveSSHTunnels.problem(for: lastError)))
            do {
                try await clock.sleep(for: delay)
            } catch {
                return nil  // stopped
            }
            let next = makeTransport(configuration)
            guard install(next) else {
                await next.stop()
                return nil
            }
            do {
                _ = try await next.start()
                return next
            } catch {
                if Task.isCancelled { return nil }
                lastError = error
            }
        }
        if !Task.isCancelled { publish(.failed(LiveSSHTunnels.problem(for: lastError))) }
        return nil
    }

    /// Makes `transport` the one `stop()` stops; false once stopped.
    private func install(_ transport: any SSHTransport) -> Bool {
        state.withLock { state in
            guard !state.isStopped else { return false }
            state.transport = transport
            return true
        }
    }

    /// The error a transport ended with; nil when it was stopped on purpose (or this task was cancelled).
    static func failure(of transport: any SSHTransport) async -> SSHError? {
        for await state in transport.stateUpdates() {
            switch state {
            case .failed(let error): return error
            case .closed: return nil
            case .idle, .connecting, .authenticating, .ready: continue
            }
        }
        return nil
    }

    private func publish(_ status: SSHTunnelStatus) {
        let finished: [AsyncStream<SSHTunnelStatus>.Continuation] = state.withLock { state in
            guard !state.isStopped else { return [] }
            state.status = status
            for subscriber in state.subscribers.values { subscriber.yield(status) }
            guard status.isFinal else { return [] }
            defer { state.subscribers.removeAll() }
            return Array(state.subscribers.values)
        }
        for subscriber in finished { subscriber.finish() }
    }
}

extension SSHTunnelStatus {
    /// Nothing follows a failure: the tunnel stays down until it's opened again.
    var isFinal: Bool {
        if case .failed = self { true } else { false }
    }
}
