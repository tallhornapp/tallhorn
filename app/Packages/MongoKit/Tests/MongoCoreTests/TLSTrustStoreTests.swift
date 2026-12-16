import Foundation
import Security
import SuiteTestSupport
import Testing

@testable import MongoCore

private func certificates(inPEM pem: String) -> [SecCertificate] {
    pem.components(separatedBy: "-----BEGIN CERTIFICATE-----").dropFirst().compactMap { block in
        let base64 = block.components(separatedBy: "-----END CERTIFICATE-----")[0]
        guard let der = Data(base64Encoded: base64, options: .ignoreUnknownCharacters) else { return nil }
        return SecCertificateCreateWithData(nil, der as CFData)
    }
}

@Test("the bundle contains the system roots as valid, de-duplicated PEM blocks")
func systemBundle() throws {
    let pem = try TLSTrustStore.pemBundle()
    let parsed = certificates(inPEM: pem)
    let anchors = try TLSTrustStore.systemAnchors()
    #expect(anchors.count > 50)
    // Every system root is there unless this Mac's user or admin trust settings say "Never Trust".
    let denied =
        try TLSTrustStore.TrustSource.keychain.settings(.user) + TLSTrustStore.TrustSource.keychain.settings(.admin)
    #expect(parsed.count >= anchors.count - denied.count)
    #expect(Set(parsed.map { SecCertificateCopyData($0) as Data }).count == parsed.count)
    #expect(pem.split(separator: "\n").allSatisfy { $0.count <= 64 })
}

private func settings(_ result: SecTrustSettingsResult) -> [[String: Any]] {
    [[kSecTrustSettingsResult as String: NSNumber(value: result.rawValue)]]
}

@Test("a root marked Never Trust in the user or admin settings leaves the bundle, even a system root")
func deniedRootsAreLeftOut() throws {
    let anchors = Array(try TLSTrustStore.systemAnchors().prefix(4))
    try #require(anchors.count == 4)
    let der = anchors.map { SecCertificateCopyData($0) as Data }
    let source = TLSTrustStore.TrustSource(
        systemAnchors: { Array(anchors.prefix(3)) },
        settings: { domain in
            switch domain {
            case .user: [(anchors[0], settings(.deny)), (anchors[2], settings(.trustRoot))]
            case .admin:
                [(anchors[1], settings(.deny)), (anchors[2], settings(.deny)), (anchors[3], settings(.trustAsRoot))]
            default: []
            }
        })
    let bundle = Set(
        certificates(inPEM: try TLSTrustStore.pemBundle(source: source)).map { SecCertificateCopyData($0) as Data })
    #expect(!bundle.contains(der[0]))  // the user's Never Trust on a system root
    #expect(!bundle.contains(der[1]))  // an administrator's Never Trust on a system root
    #expect(bundle.contains(der[2]))  // the user's Always Trust overrides the administrator
    #expect(bundle.contains(der[3]))  // an administrator's own root
    // A CA chosen explicitly is added even if the keychain distrusts it.
    let chosen = Set(
        certificates(inPEM: try TLSTrustStore.pemBundle(additionalCAs: [der[0]], source: source)).map {
            SecCertificateCopyData($0) as Data
        })
    #expect(chosen.contains(der[0]))
}

/// User settings override admin ones, which override the system default; "unspecified" defers to the next.
@Test(
    "trust precedence: user over admin over the system default",
    arguments: [
        (true, nil, nil, true), (true, .denied, nil, false), (true, nil, .denied, false),
        (true, .trusted, .denied, true),
        (true, .unspecified, .denied, false), (true, .unspecified, nil, true), (false, nil, .trusted, true),
        (false, .denied, .trusted, false), (false, .unspecified, nil, false), (false, nil, nil, false),
    ] as [(Bool, TLSTrustStore.TrustDecision?, TLSTrustStore.TrustDecision?, Bool)])
func trustPrecedence(
    isSystemAnchor: Bool, user: TLSTrustStore.TrustDecision?, admin: TLSTrustStore.TrustDecision?, included: Bool
) {
    #expect(TLSTrustStore.isIncluded(isSystemAnchor: isSystemAnchor, user: user, admin: admin) == included)
}

@Test("additional CAs are appended once and invalid ones are rejected")
func additionalCAs() throws {
    let anchor = try #require(try TLSTrustStore.systemAnchors().first)
    let der = SecCertificateCopyData(anchor) as Data
    let base = try TLSTrustStore.pemBundle()
    #expect(try TLSTrustStore.pemBundle(additionalCAs: [der]) == base)  // already present → not duplicated
    #expect(throws: TLSTrustStore.Failure.invalidCertificate(index: 0)) {
        _ = try TLSTrustStore.pemBundle(additionalCAs: [Data([1, 2, 3])])
    }
    #expect(TLSTrustStore.Failure.invalidCertificate(index: 0).description.contains("#1"))
    #expect(TLSTrustStore.Failure.keychain(-1).description.contains("-1"))
}

@Test("the bundle is written atomically, creating directories")
func writesBundle() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("trust-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = try TLSTrustStore.writeBundle(to: dir.appendingPathComponent("nested/ca.pem"))
    #expect(try String(contentsOf: url, encoding: .utf8).hasPrefix("-----BEGIN CERTIFICATE-----\n"))
}

/// Each case lists the per-entry `kSecTrustSettingsResult` values (nil = entry without a result key).
@Test(
    "trust-settings semantics: empty trusts, deny wins, root results trust",
    arguments: [
        ([UInt32?](), true),
        ([SecTrustSettingsResult.trustRoot.rawValue], true),
        ([SecTrustSettingsResult.trustAsRoot.rawValue], true),
        ([SecTrustSettingsResult.deny.rawValue], false),
        ([SecTrustSettingsResult.unspecified.rawValue], false),
        ([nil], true),  // no result key → defaults to TrustRoot
        ([SecTrustSettingsResult.trustRoot.rawValue, SecTrustSettingsResult.deny.rawValue], false),
    ] as [([UInt32?], Bool)])
func trustSemantics(results: [UInt32?], trusted: Bool) {
    let settings: [[String: Any]] = results.map { result in
        guard let result else { return ["kSecTrustSettingsPolicyName": "sslServer"] }
        return [kSecTrustSettingsResult as String: NSNumber(value: result)]
    }
    #expect((TLSTrustStore.decision(settings: settings) == .trusted) == trusted)
    #expect(
        (TLSTrustStore.decision(settings: settings) == .denied)
            == results.contains(SecTrustSettingsResult.deny.rawValue))
}

@Test("user and admin trust domains can be read (usually empty)")
func trustDomains() throws {
    _ = try TLSTrustStore.TrustSource.keychain.settings(.user)
    _ = try TLSTrustStore.TrustSource.keychain.settings(.admin)
}
