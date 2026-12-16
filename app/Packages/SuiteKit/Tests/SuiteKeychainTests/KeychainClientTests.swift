import Foundation
import SuiteKeychain
import SuiteTestSupport
import Testing

@Test("the in-memory keychain sets, overwrites, reads and deletes by service and account")
func inMemoryKeychain() throws {
    let keychain = InMemoryKeychainClient()
    try keychain.set("one", service: "s", account: "a")
    try keychain.set("two", service: "s", account: "a")
    try keychain.set("other", service: "s", account: "b")
    #expect(try keychain.get(service: "s", account: "a") == "two")
    #expect(try keychain.get(service: "t", account: "a") == nil)
    #expect(keychain.count == 2)
    try keychain.delete(service: "s", account: "a")
    try keychain.delete(service: "s", account: "missing")
    #expect(try keychain.get(service: "s", account: "a") == nil)
    #expect(keychain.count == 1)
}

/// Touches the user's real login keychain with a unique, throwaway service name, then deletes it.
@Test("the live keychain round-trips a secret", .tags(.integration), .integrationOnly)
func liveKeychainRoundTrip() throws {
    let keychain = LiveKeychainClient()
    let service = "com.bison.test.\(UUID().uuidString)"
    defer { try? keychain.delete(service: service, account: "acct") }
    #expect(try keychain.get(service: service, account: "acct") == nil)
    try keychain.set("s3cret ✓", service: service, account: "acct")
    #expect(try keychain.get(service: service, account: "acct") == "s3cret ✓")
    try keychain.set("changed", service: service, account: "acct")
    #expect(try keychain.get(service: service, account: "acct") == "changed")
    try keychain.delete(service: service, account: "acct")
    #expect(try keychain.get(service: service, account: "acct") == nil)
}

@Test("keychain errors describe the OSStatus")
func keychainErrorDescription() {
    #expect(KeychainError(status: errSecItemNotFound).description.contains("-25300"))
    #expect(LiveKeychainClient(accessGroup: "TEAM.group", usesDataProtectionKeychain: true).accessGroup == "TEAM.group")
}

@Test("switching keychains moves each secret on first read and never loses one")
func migratingKeychain() throws {
    let primary = InMemoryKeychainClient()
    let legacy = InMemoryKeychainClient()
    try legacy.set("old-password", service: "s", account: "a")
    let keychain = MigratingKeychainClient(primary: primary, legacy: legacy)
    #expect(try keychain.get(service: "s", account: "a") == "old-password")
    #expect(try primary.get(service: "s", account: "a") == "old-password")
    #expect(try legacy.get(service: "s", account: "a") == nil)
    #expect(try keychain.get(service: "s", account: "missing") == nil)

    try legacy.set("stale", service: "s", account: "b")
    try keychain.set("new", service: "s", account: "b")
    #expect(try legacy.get(service: "s", account: "b") == nil && keychain.get(service: "s", account: "b") == "new")

    try legacy.set("stale", service: "s", account: "a")
    try keychain.delete(service: "s", account: "a")
    #expect(try primary.get(service: "s", account: "a") == nil && legacy.get(service: "s", account: "a") == nil)
}

/// Without `kSecUseDataProtectionKeychain`, macOS sends a lookup, update or delete to both keychains, so the App Store
/// build's login-keychain cleanup deleted every password it had just saved in the data-protection keychain.
@Test("each live keychain's queries name the one keychain they mean")
func liveKeychainQueriesNameTheirKeychain() {
    let legacy = LiveKeychainClient().baseQuery(service: "s", account: "a")
    #expect(legacy[kSecUseDataProtectionKeychain] as? Bool == false)
    #expect(legacy[kSecAttrAccessGroup] == nil)
    let modern = LiveKeychainClient(accessGroup: "TEAM.group", usesDataProtectionKeychain: true)
        .baseQuery(service: "s", account: "a")
    #expect(modern[kSecUseDataProtectionKeychain] as? Bool == true)
    #expect(modern[kSecAttrAccessGroup] as? String == "TEAM.group")
    #expect(modern[kSecAttrService] as? String == "s" && modern[kSecAttrAccount] as? String == "a")
    #expect(modern[kSecAttrSynchronizable] as? Bool == false)
}

@Test("a saved or moved secret survives a legacy keychain whose deletes reach the new keychain too")
func migratingKeychainWithAnUnscopedLegacy() throws {
    let primary = InMemoryKeychainClient()
    let legacy = UnscopedLoginKeychain(modern: primary)
    let keychain = MigratingKeychainClient(primary: primary, legacy: legacy)

    try keychain.set("saved", service: "s", account: "a")
    #expect(try keychain.get(service: "s", account: "a") == "saved")
    #expect(try primary.get(service: "s", account: "a") == "saved")

    try legacy.set("old-password", service: "s", account: "b")
    #expect(try keychain.get(service: "s", account: "b") == "old-password")
    #expect(try primary.get(service: "s", account: "b") == "old-password")
    #expect(try legacy.own.get(service: "s", account: "b") == nil)
    #expect(try keychain.get(service: "s", account: "b") == "old-password")
}

@Test("a secret the new keychain refuses leaves the old copy where it was")
func migratingKeychainKeepsTheLegacyCopyWhenThePrimaryRefuses() throws {
    let legacy = InMemoryKeychainClient()
    try legacy.set("old-token", service: "s", account: "a")
    let keychain = MigratingKeychainClient(primary: RefusingKeychain(), legacy: legacy)
    #expect(throws: KeychainError.self) { try keychain.set("new-token", service: "s", account: "a") }
    #expect(try legacy.get(service: "s", account: "a") == "old-token")
}

@Test("a legacy keychain that can't be read is an error, not a missing secret")
func migratingKeychainFailures() {
    let keychain = MigratingKeychainClient(primary: InMemoryKeychainClient(), legacy: RefusingKeychain())
    #expect(throws: KeychainError.self) { _ = try keychain.get(service: "s", account: "a") }
    #expect(throws: KeychainError.self) { try keychain.delete(service: "s", account: "a") }
    // Setting still works: cleaning the stale legacy copy is best effort.
    #expect(throws: Never.self) { try keychain.set("x", service: "s", account: "a") }
}

private struct RefusingKeychain: KeychainClient {
    func set(_ secret: String, service: String, account: String) throws {
        throw KeychainError(status: errSecAuthFailed)
    }
    func get(service: String, account: String) throws -> String? { throw KeychainError(status: errSecAuthFailed) }
    func delete(service: String, account: String) throws { throw KeychainError(status: errSecAuthFailed) }
}
