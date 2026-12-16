import Foundation
import SuiteTestSupport
import Testing

@testable import SuiteSSH

// Public keys and fingerprints produced by `ssh-keygen -lf` (OpenSSH 10.2).
private let ed25519 = "AAAAC3NzaC1lZDI1NTE5AAAAIDYhW9s3wU6a+KqOsX2Gnjsmn1vLIlcZMedlwRFBTr7V"
private let ed25519Fingerprint = "SHA256:yJbmyu9dstKTzQ85fYlDvlx0kIwCVWIUjFwe+EmCu00"
private let ecdsa =
    "AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBCNyHj+CjVQTkVoLrjCqfYEWJvYkWswDtwuGnOjVKEFuMdCjJKHGp124vUOgobOj0s7EeVx3sH5sBvnms37sefU="
private let ecdsaFingerprint = "SHA256:cMuUzxu5YiVurTh2+bcQf3TWq2dFJfx2QSeEgRy+bOQ"

private func key(_ base64: String) throws -> SSHHostKey {
    SSHHostKey(blob: try #require(Data(base64Encoded: base64)))
}

@Test("fingerprints match ssh-keygen: SHA256 prefix, unpadded base64", .spec("CONN-16"), .timeLimit(.minutes(1)))
func hostKeyFingerprint() throws {
    #expect(try key(ed25519).fingerprint == ed25519Fingerprint)
    #expect(try key(ecdsa).fingerprint == ecdsaFingerprint)
    #expect(!ed25519Fingerprint.hasSuffix("="))
}

@Test("the algorithm is read from the key blob", .timeLimit(.minutes(1)))
func hostKeyAlgorithm() throws {
    #expect(try key(ed25519).algorithm == "ssh-ed25519")
    #expect(try key(ecdsa).algorithm == "ecdsa-sha2-nistp256")
    #expect(SSHHostKey(blob: Data([0, 0])).algorithm == "unknown")
    #expect(SSHHostKey(blob: Data([0, 0, 0, 9, 0x61])).algorithm == "unknown")  // length past the end
    #expect(SSHHostKey(blob: Data([0, 0, 0, 0])).algorithm == "unknown")  // empty name
    #expect(SSHHostKey(blob: Data([0, 0, 0, 1, 0xFF])).algorithm == "unknown")  // not UTF-8
}

@Test(
    "matching tolerates a missing prefix, padding and whitespace but not a different digest", .spec("CONN-16"),
    .timeLimit(.minutes(1)))
func hostKeyMatching() throws {
    let hostKey = try key(ed25519)
    #expect(hostKey.matches(fingerprint: ed25519Fingerprint))
    #expect(hostKey.matches(fingerprint: " sha256:yJbmyu9dstKTzQ85fYlDvlx0kIwCVWIUjFwe+EmCu00=\n"))
    #expect(hostKey.matches(fingerprint: "yJbmyu9dstKTzQ85fYlDvlx0kIwCVWIUjFwe+EmCu00"))
    #expect(!hostKey.matches(fingerprint: ecdsaFingerprint))
    #expect(!hostKey.matches(fingerprint: "SHA256:yjbmyu9dstKTzQ85fYlDvlx0kIwCVWIUjFwe+EmCu00"))  // case matters
}

@Test("configuration defaults and verifier identity", .timeLimit(.minutes(1)))
func configurationDefaults() {
    let verifier = SSHHostKeyVerifier { _ in true }
    let configuration = SSHTunnelConfiguration(
        host: "h", username: "u", authentication: .password("p"), hostKeyPolicy: .verify(verifier),
        targetHost: "db", targetPort: 27017)
    #expect(configuration.port == 22)
    #expect(configuration.localPort == 0)
    #expect(configuration.connectTimeout == .seconds(20))
    #expect(configuration.keepAliveInterval == .seconds(15))
    #expect(verifier == verifier)
    #expect(verifier != SSHHostKeyVerifier { _ in true })
    #expect(Set([verifier, verifier]).count == 1)
}

@Test(
    "policies check a key the way the tunnel does: pinned, verified once, a changed key fails closed",
    .spec("CONN-16"), .timeLimit(.minutes(1)))
func hostKeyPolicyChecks() async throws {
    let hostKey = try key(ed25519)
    try await SSHHostKeyPolicy.trustOnFirstUse.check(hostKey)
    try await SSHHostKeyPolicy.requireFingerprint(ed25519Fingerprint).check(hostKey)
    await #expect(throws: SSHError.hostKeyMismatch(expected: ecdsaFingerprint, actual: hostKey)) {
        try await SSHHostKeyPolicy.requireFingerprint(ecdsaFingerprint).check(hostKey)
    }
    let accept = SSHHostKeyVerifier { $0.algorithm == "ssh-ed25519" }
    try await SSHHostKeyPolicy.verify(accept).check(hostKey)
    await #expect(throws: SSHError.hostKeyRejected(hostKey)) {
        try await SSHHostKeyPolicy.verify(SSHHostKeyVerifier { _ in false }).check(hostKey)
    }
    // A key trusted before is never asked about: the same key passes, a different one fails closed.
    let neverAsked = SSHHostKeyVerifier { _ in
        Issue.record("a known key must not be asked about")
        return true
    }
    try await SSHHostKeyPolicy.verify(neverAsked, previous: ed25519Fingerprint).check(hostKey)
    await #expect(throws: SSHError.hostKeyMismatch(expected: ecdsaFingerprint, actual: hostKey)) {
        try await SSHHostKeyPolicy.verify(neverAsked, previous: ecdsaFingerprint).check(hostKey)
    }
}
