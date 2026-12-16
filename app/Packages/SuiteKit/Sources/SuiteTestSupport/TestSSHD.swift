import Darwin
import Foundation
import Testing

/// Whether the sshd-based functional tests should run: macOS ships `/usr/sbin/sshd`, which runs unprivileged for
/// the current user on a high port. Enabled with the integration suite (`SUITE_INTEGRATION=1`) or on its own with
/// `SUITE_SSH_TESTS=1`.
public enum SSHDAvailability {
    public static let sshd = "/usr/sbin/sshd"
    public static let keygen = "/usr/bin/ssh-keygen"

    public static var isEnabled: Bool {
        let environment = ProcessInfo.processInfo.environment
        let requested = TestEnvironment.integrationEnabled(environment) || environment["SUITE_SSH_TESTS"] == "1"
        return requested && FileManager.default.isExecutableFile(atPath: sshd)
            && FileManager.default.isExecutableFile(atPath: keygen)
    }
}

extension Trait where Self == ConditionTrait {
    /// Runs the test only when a local sshd may be started (see `SSHDAvailability`). Pair with `.tags(.ssh)`.
    public static var sshdAvailable: Self {
        .enabled(if: SSHDAvailability.isEnabled, "set SUITE_SSH_TESTS=1 (or SUITE_INTEGRATION=1) to run against sshd")
    }
}

/// Keys generated once per test process with `ssh-keygen`.
public struct TestKeys: Sendable {
    public let directory: URL
    public let hostKey: URL
    /// Fingerprint of the host key as `ssh-keygen -lf` prints it.
    public let hostFingerprint: String
    public let ed25519: URL  // unencrypted, OpenSSH format
    public let encrypted: URL  // ed25519 with `passphrase`
    public let rsaPEM: URL  // RSA in legacy PEM format
    public let stranger: URL  // valid key that is NOT authorized
    public let passphrase = "correct horse battery staple"

    public static let shared: TestKeys? = try? TestKeys()

    private init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("suite-ssh-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        hostKey = directory.appendingPathComponent("host_ed25519")
        ed25519 = directory.appendingPathComponent("client_ed25519")
        encrypted = directory.appendingPathComponent("client_encrypted")
        rsaPEM = directory.appendingPathComponent("client_rsa")
        stranger = directory.appendingPathComponent("stranger")
        try Self.keygen(["-t", "ed25519", "-N", "", "-f", hostKey.path])
        try Self.keygen(["-t", "ed25519", "-N", "", "-f", ed25519.path])
        try Self.keygen(["-t", "ed25519", "-N", passphrase, "-f", encrypted.path])
        try Self.keygen(["-t", "rsa", "-b", "2048", "-m", "PEM", "-N", "", "-f", rsaPEM.path])
        try Self.keygen(["-t", "ed25519", "-N", "", "-f", stranger.path])
        let authorized = try [ed25519, encrypted, rsaPEM].map {
            try String(contentsOf: $0.appendingPathExtension("pub"), encoding: .utf8)
        }.joined()
        try authorized.write(to: directory.appendingPathComponent("authorized_keys"), atomically: true, encoding: .utf8)
        let listing = try Self.run(SSHDAvailability.keygen, ["-l", "-E", "sha256", "-f", hostKey.path + ".pub"])
        hostFingerprint = String(listing.split(separator: " ")[1])
    }

    private static func keygen(_ arguments: [String]) throws {
        _ = try run(SSHDAvailability.keygen, ["-q", "-C", "suite-ssh-test"] + arguments)
    }

    @discardableResult
    public static func run(_ tool: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CocoaError(.executableLoad) }
        return String(decoding: data, as: UTF8.self)
    }
}

/// A private `sshd` for one test, listening on 127.0.0.1 with its own host key and authorized keys.
public final class TestSSHD: @unchecked Sendable {
    // @unchecked Sendable: all stored properties are immutable after init; Process is only terminated in stop().
    public let port: Int
    public let keys: TestKeys
    private let process: Process

    /// Which sign-in methods the server offers.
    public struct Mode: Sendable {
        public var publicKey = true
        /// Password checks always fail: an unprivileged sshd can't read password hashes.
        public var password = true
        /// keyboard-interactive through PAM (instead of password), like many production servers.
        public var keyboardInteractive = false
        /// Extra sshd_config lines, for example to offer only legacy algorithms.
        public var extraConfig = ""

        public init(
            publicKey: Bool = true, password: Bool = true, keyboardInteractive: Bool = false, extraConfig: String = ""
        ) {
            self.publicKey = publicKey
            self.password = password
            self.keyboardInteractive = keyboardInteractive
            self.extraConfig = extraConfig
        }

        public static let standard = Mode()
        /// A server that offers only weak key exchange, ciphers and MACs.
        public static let legacyOnly = Mode(
            extraConfig: """
                KexAlgorithms diffie-hellman-group14-sha1
                Ciphers aes128-cbc
                MACs hmac-sha1
                """)
        public static let keyboardInteractive = Mode(password: false, keyboardInteractive: true)
        public static let publicKeyOnly = Mode(password: false)
        public static let passwordOnly = Mode(publicKey: false)
    }

    /// Starts sshd inline. Not on a `DedicatedThread`: `Process` tracks termination through the launching
    /// thread, so launching from a short-lived thread makes `waitUntilExit()` in `stop()` hang forever.
    public static func start(_ mode: Mode = .standard) async throws -> TestSSHD {
        try TestSSHD(mode: mode)
    }

    public init(mode: Mode = .standard) throws {
        guard let keys = TestKeys.shared else { throw CocoaError(.fileNoSuchFile) }
        self.keys = keys
        var lastError: any Error = CocoaError(.featureUnsupported)
        for _ in 0..<5 {
            let port = LocalSockets.unusedPort()
            let pidFile = keys.directory.appendingPathComponent("sshd-\(port).pid")
            let config = keys.directory.appendingPathComponent("sshd-\(port).config")
            let pam = mode.keyboardInteractive
            let text = """
                Port \(port)
                ListenAddress 127.0.0.1
                HostKey \(keys.hostKey.path)
                PidFile \(pidFile.path)
                AuthorizedKeysFile \(keys.directory.appendingPathComponent("authorized_keys").path)
                StrictModes no
                UsePAM \(pam ? "yes" : "no")
                PasswordAuthentication \(mode.password ? "yes" : "no")
                PubkeyAuthentication \(mode.publicKey ? "yes" : "no")
                KbdInteractiveAuthentication \(pam ? "yes" : "no")
                AllowTcpForwarding yes
                PerSourcePenalties no
                MaxStartups 100
                LogLevel ERROR
                \(mode.extraConfig)

                """
            try text.write(to: config, atomically: true, encoding: .utf8)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: SSHDAvailability.sshd)
            process.arguments = ["-D", "-e", "-f", config.path]
            process.standardError = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            do {
                try process.run()
            } catch {
                lastError = error
                continue
            }
            if Self.waitUntilListening(port: port, process: process) {
                self.port = port
                self.process = process
                return
            }
            process.terminate()
        }
        throw lastError
    }

    private static func waitUntilListening(port: Int, process: Process) -> Bool {
        for _ in 0..<100 {
            guard process.isRunning else { return false }
            let fd = LocalSockets.connect(port: port, timeoutSeconds: 1)
            if fd >= 0 {
                close(fd)
                return true
            }
            usleep(50_000)
        }
        return false
    }

    /// Kills every per-connection `sshd-session` (the privileged monitor and its unprivileged child, which both hold
    /// the connection), dropping established sessions like a server crash.
    public func killSessions() { signalSessions(SIGKILL) }

    /// Freezes the per-connection processes: a server that's still connected but has stopped reading.
    public func pauseSessions() { signalSessions(SIGSTOP) }

    public func resumeSessions() { signalSessions(SIGCONT) }

    private func signalSessions(_ signal: Int32) {
        var pids = Self.children(of: process.processIdentifier)
        pids += pids.flatMap(Self.children(of:))
        for pid in pids { kill(pid, signal) }
    }

    private static func children(of pid: Int32) -> [Int32] {
        let output = (try? TestKeys.run("/usr/bin/pgrep", ["-P", String(pid)])) ?? ""
        return output.split(separator: "\n").compactMap { Int32($0) }
    }

    /// Stops sshd with a bounded wait: SIGTERM, then SIGKILL after 2 s. Never `waitUntilExit()`, which can block
    /// forever when the termination notification isn't delivered (e.g. under heavy parallel load).
    public func stop() {
        killSessions()
        let pid = process.processIdentifier
        guard pid > 0, kill(pid, 0) == 0 else { return }
        kill(pid, SIGTERM)
        for attempt in 0..<100 {
            if kill(pid, 0) != 0 || !process.isRunning { return }
            if attempt == 40 { kill(pid, SIGKILL) }
            usleep(50_000)
        }
    }

    deinit { stop() }
}
