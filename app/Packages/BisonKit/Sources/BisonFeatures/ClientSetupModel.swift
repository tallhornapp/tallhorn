import BisonDomain
import Foundation
import Observation
import SuiteCore

/// Reads and writes a client's config file. Injected so the read → merge → write sequence is testable.
public protocol TextFileClient: Sendable {
    /// The file's text; nil when it doesn't exist. Any other failure (permissions, not UTF-8) throws: treating it
    /// as empty would overwrite the user's other servers.
    func read(_ url: URL) throws -> String?
    /// Writes in place, so a symlinked config (dotfiles) stays a symlink.
    func write(_ text: String, to url: URL) throws
}

public struct LocalTextFiles: TextFileClient {
    public init() {}

    public func read(_ url: URL) throws -> String? {
        do {
            return try String(contentsOf: url, encoding: .utf8)
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            return nil
        }
    }

    /// The file then holds Bison's access token, and every user on the Mac can reach the loopback server: a new file
    /// is readable by its owner alone, and an existing one loses group and other access (on the file a symlink
    /// points to). The rest of the mode, and the file itself, stay as they were.
    public func write(_ text: String, to url: URL) throws {
        let data = Data(text.utf8)
        let path = url.path(percentEncoded: false)
        if !FileManager.default.fileExists(atPath: path) {
            // `open` follows a dotfiles symlink to its missing target and creates the file with this mode from the
            // start; FileManager would replace the link with a file.
            let descriptor = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            try handle.write(contentsOf: data)
            try handle.close()
            return
        }
        try data.write(to: url)
        Self.restrictToOwner(path)
    }

    /// Takes group and other access off the file at `path` (following symlinks). Best effort: the token is already
    /// written, and a file whose mode Bison may not change is still the one the user chose.
    static func restrictToOwner(_ path: String) {
        var info = stat()
        guard stat(path, &info) == 0, info.st_mode & 0o077 != 0 else { return }
        _ = chmod(path, info.st_mode & 0o7700)
    }
}

/// "Connect a client…" (MCP-14): per-client commands, links and config snippets for the running agent server.
/// The token is masked on screen until revealed; copies and file edits always use the real one.
@Observable
public final class ClientSetupModel: Identifiable {
    public var client: MCPClient = .claudeCode
    public var revealsToken = false
    /// The result of the last "Add to file" (a status line for the sheet).
    public private(set) var fileResult: Result<ClientConfigStatus, Problem>?

    public let setup: MCPClientSetup?
    public let problem: Problem?
    private let files: any TextFileClient

    public init(serverURL: URL?, token: String, files: any TextFileClient = LocalTextFiles()) {
        self.files = files
        guard let serverURL else {
            setup = nil
            problem = Problem(
                title: String(localized: "clientSetup.agentAccessIsOff", defaultValue: "Agent access is off"),
                message: String(
                    localized: "clientSetup.turnOnAllowAi",
                    defaultValue: "Turn on “Allow AI agents to use Tallhorn” first; the setup needs its address.")
            )
            return
        }
        do {
            setup = try MCPClientSetup(serverURL: serverURL, token: token)
            problem = nil
        } catch {
            setup = nil
            problem = Problem(
                title: error.message, message: error.recoverySuggestion)
        }
    }

    public var clients: [MCPClient] { MCPClient.allCases.filter(\.isAvailableInMVP) }

    /// The guide with the real token, for copying.
    public var guide: MCPClientSetupGuide? { setup?.guide(for: client) }

    /// The guide as shown: token masked unless revealed.
    public var displayedGuide: MCPClientSetupGuide? {
        (revealsToken ? setup : setup?.redacted)?.guide(for: client)
    }

    /// The real text of the artifact at `index` (what Copy puts on the pasteboard).
    public func copyText(at index: Int) -> String? {
        guard let artifacts = guide?.artifacts, artifacts.indices.contains(index) else { return nil }
        return artifacts[index].text
    }

    /// Whether the selected client's config file can be updated in place.
    public var canUpdateConfigFile: Bool { setup != nil && client.configContainerKey != nil }

    /// `text` (a config file's contents) with Tallhorn's entry added or updated. Everything else is kept as is.
    public func updatedConfig(_ text: String) -> ClientConfigMerge? {
        guard let setup, let key = client.configContainerKey else { return nil }
        do {
            let merge = try ClientConfigMerger.merge(
                text, serverName: setup.serverName, entry: setup.serverEntry(for: client), containerKey: key,
                replacing: MCPClientSetup.legacyServerNames)
            fileResult = .success(merge.previousStatus)
            return merge
        } catch {
            fileResult = .failure(Problem(title: error.message, message: error.recoverySuggestion))
            return nil
        }
    }

    /// Adds or updates Tallhorn's entry in the config file the user picked, keeping everything else.
    public func addToFile(at url: URL) {
        let text: String
        do {
            text = try files.read(url) ?? ""
        } catch {
            return fileFailed(error)
        }
        guard let merge = updatedConfig(text), merge.needsWrite else { return }
        do {
            try files.write(merge.text, to: url)
        } catch {
            fileFailed(error)
        }
    }

    /// Records a failure to read or write the file itself.
    public func fileFailed(_ error: any Error) {
        fileResult = .failure(
            Problem(
                title: String(localized: "clientSetup.couldntUpdateTheFile", defaultValue: "Couldn't update the file"),
                message: error.localizedDescription))
    }
}
