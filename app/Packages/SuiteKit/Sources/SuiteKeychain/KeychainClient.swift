import Foundation
import Security
import Synchronization

/// Stores small secrets (passwords, passphrases, tokens) as generic-password Keychain items.
/// Secrets never go to the app database, UserDefaults, logs or exports.
public protocol KeychainClient: Sendable {
    func set(_ secret: String, service: String, account: String) throws
    func get(service: String, account: String) throws -> String?
    func delete(service: String, account: String) throws
}

public struct KeychainError: Error, Sendable, Hashable, CustomStringConvertible {
    public let status: OSStatus
    public init(status: OSStatus) { self.status = status }
    public var description: String {
        let message = SecCopyErrorMessageString(status, nil).map { $0 as String } ?? "unknown error"
        return "Keychain error \(status): \(message)"
    }
}

/// The real Keychain.
///
/// `usesDataProtectionKeychain` selects the modern data-protection keychain (no per-app ACL prompts, the
/// accessibility class is enforced, items are tied to the app's access group). It needs an app signed by a
/// team, with an application identifier from a provisioning profile; ad-hoc signed Debug builds can't use it and stay on
/// the login keychain.
public struct LiveKeychainClient: KeychainClient {
    public let accessGroup: String?
    public let usesDataProtectionKeychain: Bool

    public init(accessGroup: String? = nil, usesDataProtectionKeychain: Bool = false) {
        self.accessGroup = accessGroup
        self.usesDataProtectionKeychain = usesDataProtectionKeychain
    }

    public func set(_ secret: String, service: String, account: String) throws {
        let query = baseQuery(service: service, account: account)
        let attributes: [CFString: Any] = [
            kSecValueData: Data(secret.utf8),
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attributes) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    public func get(service: String, account: String) throws -> String? {
        var query = baseQuery(service: service, account: account)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw KeychainError(status: status) }
        return String(decoding: data, as: UTF8.self)
    }

    public func delete(service: String, account: String) throws {
        let status = SecItemDelete(baseQuery(service: service, account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }

    /// The item's query. It always names its keychain: without `kSecUseDataProtectionKeychain`, macOS sends lookups,
    /// updates and deletes to the login keychain *and*, for an app with an application identifier, the data-protection
    /// keychain. A release build would then read a secret that another program left in the login keychain.
    package func baseQuery(service: String, account: String) -> [CFString: Any] {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecAttrSynchronizable: false,
            kSecUseDataProtectionKeychain: usesDataProtectionKeychain,
        ]
        if let accessGroup { query[kSecAttrAccessGroup] = accessGroup }
        return query
    }
}

/// An in-memory keychain for tests, previews, UI tests and QA mode (never touches the real Keychain).
public final class InMemoryKeychainClient: KeychainClient {
    private let items = Mutex<[String: String]>([:])

    public init() {}

    public func set(_ secret: String, service: String, account: String) throws {
        items.withLock { $0[key(service, account)] = secret }
    }

    public func get(service: String, account: String) throws -> String? {
        items.withLock { $0[key(service, account)] }
    }

    public func delete(service: String, account: String) throws {
        _ = items.withLock { $0.removeValue(forKey: key(service, account)) }
    }

    public var count: Int { items.withLock { $0.count } }

    private func key(_ service: String, _ account: String) -> String { service + "\u{0}" + account }
}
