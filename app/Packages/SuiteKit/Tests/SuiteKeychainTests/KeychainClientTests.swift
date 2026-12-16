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
    let service = "suite.keychain.test.\(UUID().uuidString)"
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

/// Without `kSecUseDataProtectionKeychain`, macOS sends a lookup, update or delete to both keychains.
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
