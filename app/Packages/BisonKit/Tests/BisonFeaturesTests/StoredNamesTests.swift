import BisonDomain
import Foundation
import Testing

@testable import BisonFeatures

// What the app leaves on a Mac is named after Tallhorn (ADR 0023). These names are permanent since 1.4.0: a changed one
// hides everything people have saved, so a failure here means a migration is missing, not that the test is out of date.

@Test("secrets are saved under Tallhorn's Keychain services", .spec("CONN-06"))
func keychainServiceNames() {
    #expect(StoredConnectionRepository.keychainService == "app.tallhorn.connection")
    #expect(AgentsHost.keychainService == "app.tallhorn.mcp")
}

@Test("shared dashboards and saved queries name Tallhorn's formats", .spec("DSH-01"), .spec("QRY-05"))
func fileFormatNames() {
    #expect(DashboardFile.format == "tallhorn.dashboard")
    #expect(FileSavedQueries.format == "tallhorn.savedQueries")
}

@MainActor
@Test("connections are saved in Tallhorn.sqlite in the data directory, and are there at the next launch")
func databaseFileName() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: "stored-names-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let configuration = LaunchConfiguration(mode: .qa, dataDirectory: directory)

    let first = AppEnvironment.compose(for: configuration)
    let database = try #require(first.database)
    let repository = StoredConnectionRepository(database: database, keychain: first.keychain)
    try repository.save(ConnectionProfile(name: "Kept", uri: "mongodb://127.0.0.1:1"))

    let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
    #expect(files.contains("Tallhorn.sqlite"))
    #expect(!files.contains { $0.localizedCaseInsensitiveContains("bison") })
    #expect(AppEnvironment.compose(for: configuration).workspace.connections.map(\.profile.name) == ["Kept"])
}
