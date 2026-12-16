import BisonDomain
import BisonFeatures
import Foundation
import SuiteKeychain

public struct FakeError: Error, CustomStringConvertible {
    public let description: String
    public init(_ description: String = "fake failure") { self.description = description }
}

/// A keychain whose every operation fails.
public struct FailingKeychainClient: KeychainClient {
    public init() {}
    public func set(_ secret: String, service: String, account: String) throws { throw FakeError("keychain set") }
    public func get(service: String, account: String) throws -> String? { throw FakeError("keychain get") }
    public func delete(service: String, account: String) throws { throw FakeError("keychain delete") }
}

/// A repository whose writes fail (reads return nothing) — for error-path tests.
public struct FailingConnectionRepository: ConnectionRepository {
    public init() {}
    public func loadAll() throws -> [ConnectionProfile] { [] }
    public func save(_ profile: ConnectionProfile, password: PasswordChange, ssh: SSHSecretChanges) throws {
        throw FakeError("save")
    }
    public func delete(_ id: UUID) throws { throw FakeError("delete") }
    public func password(for id: UUID) throws -> String? { throw FakeError("password") }
    public func sshSecrets(for id: UUID) throws -> SSHSecrets { throw FakeError("ssh secrets") }
    public func resolvedURI(for profile: ConnectionProfile) throws -> String { throw FakeError("resolve") }
    public func resolvingSecretOptions(in uri: String, savedFor id: UUID) throws -> String {
        throw FakeError("secret options")
    }
}
