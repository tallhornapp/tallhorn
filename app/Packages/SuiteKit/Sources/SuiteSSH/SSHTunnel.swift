import Foundation
import Synchronization

/// A local port forward through an SSH server. Lets an app swap the built-in client for a fake in tests.
public protocol SSHTransport: AnyObject, Sendable {
    var state: SSHTunnelState { get }
    /// Starts with the current state; ends after `failed` or `closed`.
    func stateUpdates() -> AsyncStream<SSHTunnelState>
    /// Connects, verifies the host key, authenticates and starts listening. Returns the local port.
    func start() async throws(SSHError) -> Int
    /// Closes every forwarded connection and the session, and waits until that is done, even when the calling task is
    /// cancelled.
    func stop() async
}

/// The built-in libssh2 SSH client: forwards `127.0.0.1:<localPort>` to `targetHost:targetPort` as seen from the
/// SSH server, like `ssh -N -L`, with any number of concurrent connections. Unlike `ssh -L`, by default only this
/// process may use the port (`SSHTunnelConfiguration.allowedClients`).
///
/// A tunnel is single-use: once it has failed or closed, create a new one. Works inside the App Sandbox (needs the
/// `network.client` and `network.server` entitlements; the listener binds to loopback only). Everything libssh2
/// does runs on one dedicated thread per tunnel, never on the main thread or the cooperative pool.
public final class SSHTunnel: SSHTransport {
    public let configuration: SSHTunnelConfiguration
    private let broadcaster = SSHStateBroadcaster()
    private let engine: SSHTunnelEngine
    private let launched = Mutex(false)

    public init(configuration: SSHTunnelConfiguration) {
        self.configuration = configuration
        engine = SSHTunnelEngine(configuration: configuration, broadcaster: broadcaster)
    }

    deinit {
        engine.requestStop()
    }

    public var state: SSHTunnelState { broadcaster.state }

    public func stateUpdates() -> AsyncStream<SSHTunnelState> { broadcaster.stream() }

    /// Starts the tunnel (or joins a start already in progress) and returns the local port once it is ready.
    /// Cancelling the calling task stops the tunnel.
    public func start() async throws(SSHError) -> Int {
        let updates = broadcaster.stream()
        let shouldLaunch = launched.withLock { launched in
            defer { launched = true }
            return !launched
        }
        if shouldLaunch { engine.launch() }
        let engine = self.engine
        let result: Result<Int, SSHError> = await withTaskCancellationHandler {
            for await state in updates {
                switch state {
                case .ready(let port, _): return .success(port)
                case .failed(let error): return .failure(error)
                case .closed: return .failure(.cancelled)
                case .idle, .connecting, .authenticating: continue
                }
            }
            return .failure(.cancelled)
        } onCancel: {
            engine.requestStop()
        }
        return try result.get()
    }

    public func stop() async {
        let wasLaunched = launched.withLock { launched in
            defer { launched = true }  // a stopped tunnel never starts
            return launched
        }
        if wasLaunched {
            engine.requestStop()
        } else {
            broadcaster.update(.closed)
        }
        // Not by following `stateUpdates()`, which ends at once in a cancelled task: callers free what the engine
        // uses (a listener, a key file's access) as soon as this returns.
        await broadcaster.waitUntilTerminal()
    }
}
