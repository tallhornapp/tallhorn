import SuiteKeychain

/// The login keychain as macOS treats a query that doesn't name its keychain (no `kSecUseDataProtectionKeychain`):
/// its lookups (the data-protection keychain, `modern`, first) and deletes reach `modern` as well, while adds stay in
/// the login keychain. Lets a test check that a secret saved in the data-protection keychain survives the login
/// keychain's cleanup.
public struct UnscopedLoginKeychain: KeychainClient {
    /// The login keychain's own items.
    public let own = InMemoryKeychainClient()
    public let modern: any KeychainClient

    public init(modern: any KeychainClient) { self.modern = modern }

    public func set(_ secret: String, service: String, account: String) throws {
        try own.set(secret, service: service, account: account)
    }

    public func get(service: String, account: String) throws -> String? {
        try modern.get(service: service, account: account) ?? own.get(service: service, account: account)
    }

    public func delete(service: String, account: String) throws {
        try own.delete(service: service, account: account)
        try modern.delete(service: service, account: account)
    }
}
