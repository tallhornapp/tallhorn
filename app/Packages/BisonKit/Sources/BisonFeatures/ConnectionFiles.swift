import BisonDomain
import Foundation
import SuiteCore
import Synchronization

/// Opens the files a connection reads (a CA file and a client certificate its connection string names, its SSH key and
/// config files) for as long as the connection uses them.
///
/// Under the App Sandbox a file is readable only while access to it is held: the file panel grants it for one launch,
/// and a security-scoped bookmark made then grants it again after relaunch (CONN-04, CONN-16). OpenSSL reads the files
/// when the pool opens, and the SSH tunnel reads its key each time it (re)connects, so access starts before that and
/// stops when the connection closes.
public nonisolated protocol ConnectionFileAccess: Sendable {
    /// A bookmark for a file the user just chose, so Bison can open it again after relaunch.
    func bookmark(for url: URL) async throws -> Data
    /// Starts access to every file `profile`'s URI names, or explains which one can't be opened (a `Problem`, or for
    /// the SSH tunnel's key and config files an `SSHTunnelFailure`). Release the grant when the connection closes.
    func open(_ profile: ConnectionProfile) async throws -> ConnectionFileGrant
}

/// Access to a connection's files, held until `release()`.
public nonisolated final class ConnectionFileGrant: Sendable {
    /// The URI to connect with: the profile's, with the current path of any file that moved.
    public let uri: String
    /// Paths that changed since the bookmarks were made (old → new): the saved URI should name the new ones.
    public let movedPaths: [String: String]
    /// Fresh bookmarks, by path, for files whose bookmark was stale or that moved.
    public let refreshedBookmarks: [String: Data]
    private let stop: Mutex<(@Sendable () -> Void)?>

    public init(
        uri: String, movedPaths: [String: String] = [:], refreshedBookmarks: [String: Data] = [:],
        release: @escaping @Sendable () -> Void = {}
    ) {
        self.uri = uri
        self.movedPaths = movedPaths
        self.refreshedBookmarks = refreshedBookmarks
        stop = Mutex(release)
    }

    /// Whether the saved profile should be updated with `movedPaths` and `refreshedBookmarks`.
    public var hasChanges: Bool { !movedPaths.isEmpty || !refreshedBookmarks.isEmpty }

    /// `ssh` with the current paths of its key and config files, should either have moved.
    public func current(_ ssh: SSHSettings?) -> SSHSettings? {
        guard var ssh else { return nil }
        ssh.keyFilePath = ssh.keyFilePath.map { movedPaths[$0] ?? $0 }
        ssh.configFilePath = ssh.configFilePath.map { movedPaths[$0] ?? $0 }
        return ssh
    }

    /// Stops access to the files. Only the first call does anything.
    public func release() {
        let stop = self.stop.withLock { stop in
            defer { stop = nil }
            return stop
        }
        stop?()
    }

    /// `profile` updated with what changed: moved files' new paths in its URI and their new bookmarks.
    public func applied(to profile: ConnectionProfile) -> ConnectionProfile {
        guard hasChanges else { return profile }
        var updated = profile
        if !movedPaths.isEmpty, var uri = try? MongoURI(parsing: profile.uri) {
            for file in ConnectionFile.allCases {
                if let old = uri.path(of: file), let new = movedPaths[old] { uri.setPath(new, of: file) }
            }
            updated.uri = uri.string
        }
        updated.ssh = current(profile.ssh)
        for old in movedPaths.keys { updated.fileBookmarks[old] = nil }
        updated.fileBookmarks.merge(refreshedBookmarks) { $1 }
        return updated
    }
}

/// The App Sandbox's security-scoped bookmarks (the app's `files.bookmarks.app-scope` entitlement).
public nonisolated struct SecurityScopedConnectionFiles: ConnectionFileAccess {
    public init() {}

    public func bookmark(for url: URL) async throws -> Data {
        try await Self.makeBookmark(for: url)
    }

    public func open(_ profile: ConnectionProfile) async throws -> ConnectionFileGrant {
        try await Self.open(profile)
    }

    /// Read-only: OpenSSL only reads these files.
    private static let creationOptions: URL.BookmarkCreationOptions = [
        .withSecurityScope, .securityScopeAllowOnlyReadAccess,
    ]

    /// File system work (bookmarks resolve through the disk and may touch other volumes): off the main actor.
    @concurrent
    static func makeBookmark(for url: URL) async throws -> Data {
        // A file panel's URL grants access only while it's accessed, and a bookmark can be made only then.
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        return try url.bookmarkData(options: creationOptions, includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    /// The files a connection reads: those its URI names (a URI that doesn't parse names none Bison could open; the
    /// connector explains what's wrong with it), then its SSH key and config files.
    static func files(of profile: ConnectionProfile, uri: MongoURI?) -> [(kind: ConnectionFileKind, path: String)] {
        var files = ConnectionFile.allCases.compactMap { file in
            uri?.path(of: file).map { (ConnectionFileKind.uri(file), $0) }
        }
        if let ssh = profile.ssh {
            if let key = ssh.keyFilePath, ssh.authentication == .privateKey { files.append((.sshKey, key)) }
            if let config = ssh.configFilePath { files.append((.sshConfig, config)) }
        }
        return files
    }

    @concurrent
    static func open(_ profile: ConnectionProfile) async throws -> ConnectionFileGrant {
        var uri = try? MongoURI(parsing: profile.uri)
        let files = files(of: profile, uri: uri)
        guard !files.isEmpty else { return ConnectionFileGrant(uri: profile.uri) }
        var accessed: [URL] = []
        var moved: [String: String] = [:]
        var refreshed: [String: Data] = [:]
        var opening: ConnectionFileKind?
        do {
            for (file, path) in files {
                opening = file
                guard let bookmark = profile.fileBookmarks[path] else {
                    // A path typed into the URI, or saved before Bison kept bookmarks: readable only outside the
                    // sandbox (debug builds).
                    try checkReadable(URL(fileURLWithPath: path), file: file)
                    continue
                }
                var isStale = false
                let url: URL
                do {
                    url = try URL(
                        resolvingBookmarkData: bookmark, options: .withSecurityScope, relativeTo: nil,
                        bookmarkDataIsStale: &isStale)
                } catch {
                    throw ConnectionFileProblems.missing(file, path: path, error: error)
                }
                guard url.startAccessingSecurityScopedResource() else {
                    throw ConnectionFileProblems.unreadable(file, path: url.path, error: nil)
                }
                accessed.append(url)
                try checkReadable(url, file: file)
                // Bookmarks resolve to real paths (/private/var/…): only a different file location counts as a move.
                let current = url.resolvingSymlinksInPath().path
                if current != URL(fileURLWithPath: path).resolvingSymlinksInPath().path {
                    moved[path] = current
                    if case .uri(let named) = file { uri?.setPath(current, of: named) }
                }
                // Apple's advice for a stale bookmark: make a new one while the file is accessed.
                if isStale || moved[path] != nil,
                    let fresh = try? url.bookmarkData(
                        options: creationOptions, includingResourceValuesForKeys: nil, relativeTo: nil)
                {
                    refreshed[moved[path] ?? path] = fresh
                }
            }
        } catch {
            for url in accessed { url.stopAccessingSecurityScopedResource() }
            // The tunnel's files are its failures: their problems name the user's paths, which agents never hear.
            if opening?.isSSH == true, let problem = error as? Problem { throw SSHTunnelFailure(problem) }
            throw error
        }
        let urls = accessed
        return ConnectionFileGrant(
            uri: moved.isEmpty ? profile.uri : uri?.string ?? profile.uri, movedPaths: moved,
            refreshedBookmarks: refreshed, release: { for url in urls { url.stopAccessingSecurityScopedResource() } })
    }

    /// Opening is the only reliable test: the sandbox refuses the open, not the existence check.
    private static func checkReadable(_ url: URL, file: ConnectionFileKind) throws {
        do {
            let handle = try FileHandle(forReadingFrom: url)
            try? handle.close()
        } catch {
            throw isMissing(error)
                ? ConnectionFileProblems.missing(file, path: url.path, error: error)
                : ConnectionFileProblems.unreadable(file, path: url.path, error: error)
        }
    }

    /// "No such file", in whichever form Foundation reports it.
    private static func isMissing(_ error: any Error) -> Bool {
        let error = error as NSError
        if error.domain == NSCocoaErrorDomain, [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code) {
            return true
        }
        if error.domain == NSPOSIXErrorDomain, error.code == Int(ENOENT) { return true }
        return (error.userInfo[NSUnderlyingErrorKey] as? NSError).map(isMissing) ?? false
    }
}

/// A file the connection string names (its CA file or client certificate) that couldn't be opened when connecting
/// (CONN-04). `error` is what the user reads, naming the file, where it was and the system's reason; agents hear only
/// `agentText` (MCP-36). The SSH tunnel's files fail as its failures (`SSHTunnelFailure`).
nonisolated struct ConnectionFileFailure: Error {
    let error: any Error

    /// What agents hear of it: plain English naming only the connection.
    static func agentText(connection name: String) -> String {
        "A file the connection “\(name)” uses (its CA file or client certificate) can't be opened. The user can see "
            + "why in Tallhorn."
    }
}

/// A file a connection reads: one its connection string names, or its SSH key or config file (CONN-16).
nonisolated enum ConnectionFileKind: Sendable, Hashable {
    case uri(ConnectionFile)
    case sshKey
    case sshConfig

    var isSSH: Bool {
        if case .uri = self { false } else { true }
    }
}

/// What the user reads when a connection's file can't be opened.
nonisolated enum ConnectionFileProblems {
    static func missing(_ file: ConnectionFileKind, path: String, error: (any Error)?) -> Problem {
        let name = (path as NSString).lastPathComponent
        let title =
            switch file {
            case .uri(.certificateAuthority):
                String(localized: "connectionFiles.caFileMissing", defaultValue: "Can't find the CA file “\(name)”")
            case .uri(.clientCertificate):
                String(
                    localized: "connectionFiles.clientCertificateMissing",
                    defaultValue: "Can't find the client certificate “\(name)”")
            case .sshKey:
                String(
                    localized: "connectionFiles.sshKeyMissing", defaultValue: "Can't find the SSH key file “\(name)”")
            case .sshConfig:
                String(
                    localized: "connectionFiles.sshConfigMissing",
                    defaultValue: "Can't find the SSH config file “\(name)”")
            }
        return Problem(
            title: title,
            message: String(
                localized: "connectionFiles.movedOrDeleted", defaultValue: "It was moved or deleted."),
            recoverySuggestion: file.isSSH
                ? String(
                    localized: "connectionFiles.chooseAgainSSH",
                    defaultValue: "Choose the file again in Edit Connection ▸ SSH.")
                : String(
                    localized: "connectionFiles.chooseAgain",
                    defaultValue: "Choose the file again in Edit Connection ▸ TLS."),
            details: details(path: path, error: error))
    }

    static func unreadable(_ file: ConnectionFileKind, path: String, error: (any Error)?) -> Problem {
        let name = (path as NSString).lastPathComponent
        let title =
            switch file {
            case .uri(.certificateAuthority):
                String(
                    localized: "connectionFiles.caFileUnreadable",
                    defaultValue: "Tallhorn can't open the CA file “\(name)”")
            case .uri(.clientCertificate):
                String(
                    localized: "connectionFiles.clientCertificateUnreadable",
                    defaultValue: "Tallhorn can't open the client certificate “\(name)”")
            case .sshKey:
                String(
                    localized: "connectionFiles.sshKeyUnreadable",
                    defaultValue: "Tallhorn can't open the SSH key file “\(name)”")
            case .sshConfig:
                String(
                    localized: "connectionFiles.sshConfigUnreadable",
                    defaultValue: "Tallhorn can't open the SSH config file “\(name)”")
            }
        return Problem(
            title: title,
            message: String(
                localized: "connectionFiles.noPermission",
                defaultValue: "Tallhorn can only open files you choose in the connection editor."),
            recoverySuggestion: file.isSSH
                ? String(
                    localized: "connectionFiles.chooseToKeepSSH",
                    defaultValue:
                        "Choose the file in Edit Connection ▸ SSH, so Tallhorn can open it now and after relaunch.")
                : String(
                    localized: "connectionFiles.chooseToKeep",
                    defaultValue:
                        "Choose the file in Edit Connection ▸ TLS, so Tallhorn can open it now and after relaunch."),
            details: details(path: path, error: error))
    }

    private static func details(path: String, error: (any Error)?) -> String {
        error.map { "\(path)\n\(String(describing: $0))" } ?? path
    }
}
