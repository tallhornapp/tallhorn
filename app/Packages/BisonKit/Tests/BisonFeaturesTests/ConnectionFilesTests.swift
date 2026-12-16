import BisonDomain
import BisonFeatures
import Foundation
import SuiteCore
import SuiteTestSupport
import Testing

/// A folder with one file in it; paths are canonical (`/private/var/…`), as bookmarks resolve them.
private func temporaryFile(_ name: String = "ca.pem") throws -> (folder: URL, file: URL) {
    let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appending(path: "bison-files-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let file = folder.appending(path: name)
    try Data("-----BEGIN CERTIFICATE-----".utf8).write(to: file)
    return (folder, file)
}

private func profile(_ file: ConnectionFile = .certificateAuthority, path: String, bookmarks: [String: Data] = [:])
    -> ConnectionProfile
{
    var uri = MongoURI(hosts: [MongoURI.Host("h")])
    uri.tls = true
    uri.setPath(path, of: file)
    return ConnectionProfile(name: "TLS", uri: uri.string, fileBookmarks: bookmarks)
}

@Test("a bookmarked file opens, and the connection string stays as it was", .spec("CONN-04"))
func bookmarkedFileOpens() async throws {
    let (folder, file) = try temporaryFile()
    defer { try? FileManager.default.removeItem(at: folder) }
    let access = SecurityScopedConnectionFiles()
    let bookmark = try await access.bookmark(for: file)
    let tls = profile(path: file.path, bookmarks: [file.path: bookmark])
    let grant = try await access.open(tls)
    #expect(grant.uri == tls.uri && !grant.hasChanges)
    #expect(grant.applied(to: tls) == tls)
    grant.release()
    grant.release()  // only the first call does anything
}

@Test("a bookmarked file that moved is followed, with its new path and a fresh bookmark to save", .spec("CONN-04"))
func movedFileFollowed() async throws {
    let (folder, file) = try temporaryFile()
    defer { try? FileManager.default.removeItem(at: folder) }
    let access = SecurityScopedConnectionFiles()
    let tls = profile(path: file.path, bookmarks: [file.path: try await access.bookmark(for: file)])
    let moved = folder.appending(path: "renamed.pem")
    try FileManager.default.moveItem(at: file, to: moved)

    let grant = try await access.open(tls)
    defer { grant.release() }
    var expected = try MongoURI(parsing: tls.uri)
    expected.tlsCAFile = moved.path
    #expect(grant.uri == expected.string)
    #expect(grant.movedPaths == [file.path: moved.path])
    #expect(Array(grant.refreshedBookmarks.keys) == [moved.path])
    let updated = grant.applied(to: tls)
    #expect(updated.uri == expected.string && Array(updated.fileBookmarks.keys) == [moved.path])
    // The fresh bookmark opens the file at its new place.
    let again = try await access.open(updated)
    #expect(again.uri == updated.uri && !again.hasChanges)
    again.release()
}

@Test("a deleted file, or a bookmark that can't be read, is explained by name", .spec("CONN-04"))
func missingFileExplained() async throws {
    let (folder, file) = try temporaryFile()
    defer { try? FileManager.default.removeItem(at: folder) }
    let access = SecurityScopedConnectionFiles()
    let bookmark = try await access.bookmark(for: file)
    try FileManager.default.removeItem(at: file)
    let problem = await #expect(throws: Problem.self) {
        _ = try await access.open(profile(path: file.path, bookmarks: [file.path: bookmark]))
    }
    #expect(problem?.title == "Can't find the CA file “ca.pem”")
    #expect(problem?.message == "It was moved or deleted.")
    #expect(problem?.recoverySuggestion == "Choose the file again in Edit Connection ▸ TLS.")
    #expect(problem?.details?.hasPrefix(file.path) == true)

    let garbage = await #expect(throws: Problem.self) {
        _ = try await access.open(
            profile(.clientCertificate, path: "/x/me.pem", bookmarks: ["/x/me.pem": Data("not a bookmark".utf8)]))
    }
    #expect(garbage?.title == "Can't find the client certificate “me.pem”")
}

@Test("a path typed without a bookmark opens only if it's readable, and says why not", .spec("CONN-04"))
func typedPathChecked() async throws {
    let (folder, file) = try temporaryFile("client.pem")
    defer { try? FileManager.default.removeItem(at: folder) }
    let access = SecurityScopedConnectionFiles()
    // Outside the sandbox (tests, debug builds) a readable path is enough.
    let readable = profile(.clientCertificate, path: file.path)
    let grant = try await access.open(readable)
    #expect(grant.uri == readable.uri)
    grant.release()

    let missing = await #expect(throws: Problem.self) {
        _ = try await access.open(profile(path: folder.appending(path: "nope.pem").path))
    }
    #expect(missing?.title == "Can't find the CA file “nope.pem”")

    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path) }
    let unreadable = await #expect(throws: Problem.self) {
        _ = try await access.open(profile(.clientCertificate, path: file.path))
    }
    #expect(unreadable?.title == "Tallhorn can't open the client certificate “client.pem”")
    #expect(unreadable?.message == "Tallhorn can only open files you choose in the connection editor.")
    let unreadableCA = await #expect(throws: Problem.self) {
        _ = try await access.open(profile(path: file.path))
    }
    #expect(unreadableCA?.title == "Tallhorn can't open the CA file “client.pem”")
}

@Test("connection strings without files, or that don't parse, pass through untouched", .spec("CONN-04"))
func nothingToOpen() async throws {
    let access = SecurityScopedConnectionFiles()
    for uri in ["mongodb://h/?tls=true", "not a uri"] {
        let plain = ConnectionProfile(name: "x", uri: uri)
        let grant = try await access.open(plain)
        #expect(grant.uri == uri && !grant.hasChanges)
        grant.release()
    }
    // A grant for a URI that no longer parses still records the new bookmarks.
    let grant = ConnectionFileGrant(uri: "x", movedPaths: ["/a": "/b"], refreshedBookmarks: ["/b": Data([1])])
    let updated = grant.applied(to: ConnectionProfile(name: "x", uri: "bad", fileBookmarks: ["/a": Data([0])]))
    #expect(updated.uri == "bad" && updated.fileBookmarks == ["/b": Data([1])])
}

// MARK: SSH (CONN-16)

@Test(
    "the SSH key and config files open through their bookmarks, and are followed when they move", .spec("CONN-16"),
    .timeLimit(.minutes(3)))
func sshFilesOpen() async throws {
    let (folder, key) = try temporaryFile("id_work")
    defer { try? FileManager.default.removeItem(at: folder) }
    let config = folder.appending(path: "config")
    try Data("Host work\n  HostName real.example.com\n".utf8).write(to: config)
    let access = SecurityScopedConnectionFiles()
    var ssh = SSHSettings(host: "work", authentication: .privateKey, keyFilePath: key.path, configFilePath: config.path)
    let profile = ConnectionProfile(
        name: "x", uri: "not a uri",
        fileBookmarks: [
            key.path: try await access.bookmark(for: key), config.path: try await access.bookmark(for: config),
        ], ssh: ssh)
    let moved = folder.appending(path: "id_moved")
    try FileManager.default.moveItem(at: key, to: moved)

    let grant = try await access.open(profile)
    defer { grant.release() }
    #expect(grant.movedPaths == [key.path: moved.path] && grant.uri == "not a uri")
    ssh.keyFilePath = moved.path
    #expect(grant.current(profile.ssh) == ssh)
    #expect(grant.current(nil) == nil)
    let updated = grant.applied(to: profile)
    #expect(updated.ssh == ssh && updated.fileBookmarks.keys.sorted() == [config.path, moved.path].sorted())
    // With password authentication the key file isn't needed, so it isn't opened.
    var password = profile
    password.ssh?.authentication = .password
    password.fileBookmarks = [:]
    try FileManager.default.removeItem(at: moved)
    let configOnly = try await access.open(password)
    #expect(!configOnly.hasChanges)
    configOnly.release()
}

@Test(
    "an SSH file that's gone or can't be read is explained, pointing at the SSH section, as the tunnel's failure",
    .spec("CONN-16", "MCP-36"), .timeLimit(.minutes(3)))
func sshFileProblems() async throws {
    let (folder, key) = try temporaryFile("id_work")
    defer { try? FileManager.default.removeItem(at: folder) }
    let access = SecurityScopedConnectionFiles()
    func profile(key: String? = nil, config: String? = nil) -> ConnectionProfile {
        ConnectionProfile(
            name: "x", uri: "mongodb://h",
            ssh: SSHSettings(host: "b", authentication: .privateKey, keyFilePath: key, configFilePath: config))
    }
    // The tunnel's own failures (their problems name the user's paths, which agents never hear).
    let missingKey = await #expect(throws: SSHTunnelFailure.self) {
        _ = try await access.open(profile(key: folder.appending(path: "nope").path))
    }
    #expect(missingKey?.reason == .failed)
    #expect(missingKey?.problem.title == "Can't find the SSH key file “nope”")
    #expect(missingKey?.problem.recoverySuggestion == "Choose the file again in Edit Connection ▸ SSH.")
    #expect(missingKey?.problem.details?.contains(folder.path) == true)
    let missingConfig = await #expect(throws: SSHTunnelFailure.self) {
        _ = try await access.open(profile(config: folder.appending(path: "config").path))
    }
    #expect(missingConfig?.problem.title == "Can't find the SSH config file “config”")

    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: key.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key.path) }
    let unreadableKey = await #expect(throws: SSHTunnelFailure.self) {
        _ = try await access.open(profile(key: key.path))
    }
    #expect(unreadableKey?.problem.title == "Tallhorn can't open the SSH key file “id_work”")
    #expect(
        unreadableKey?.problem.recoverySuggestion
            == "Choose the file in Edit Connection ▸ SSH, so Tallhorn can open it now and after relaunch.")
    let unreadableConfig = await #expect(throws: SSHTunnelFailure.self) {
        _ = try await access.open(profile(config: key.path))
    }
    #expect(unreadableConfig?.problem.title == "Tallhorn can't open the SSH config file “id_work”")
}
