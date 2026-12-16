import Foundation
import Security

/// Builds the CA bundle OpenSSL (inside libmongoc) verifies servers against.
///
/// OpenSSL can't read the macOS Keychain, and without an explicit `ca_file` it would look in the build
/// machine's `OPENSSLDIR` — which doesn't exist on users' Macs. So Bison exports the system roots plus
/// any roots the user or an administrator (MDM) trusts to a PEM file and passes it as `ca_file`.
/// Certificates explicitly marked "Never Trust" in Keychain Access are left out.
public enum TLSTrustStore {
    public enum Failure: Error, Sendable, Equatable, CustomStringConvertible {
        case keychain(OSStatus)
        case invalidCertificate(index: Int)

        public var description: String {
            switch self {
            case .keychain(let status):
                String(
                    localized: "tlsTrustStore.keychain",
                    defaultValue: "The system certificate store couldn't be read (\(String(status)))."
                )
            case .invalidCertificate(let index):
                String(
                    localized: "tlsTrustStore.invalidCertificate",
                    defaultValue: "Additional CA certificate #\(index + 1) isn't a valid certificate.")
            }
        }
    }

    /// PEM text for every trusted root, de-duplicated, followed by `additionalCAs` (DER).
    public static func pemBundle(additionalCAs: [Data] = []) throws -> String {
        try pemBundle(additionalCAs: additionalCAs, source: .keychain)
    }

    static func pemBundle(additionalCAs: [Data] = [], source: TrustSource) throws -> String {
        let system = try source.systemAnchors()
        let admin = try source.settings(.admin)
        let user = try source.settings(.user)
        let systemDER = Set(system.map { SecCertificateCopyData($0) as Data })
        func decisions(_ entries: [(SecCertificate, [[String: Any]])]) -> [Data: TrustDecision] {
            Dictionary(
                entries.map { (SecCertificateCopyData($0.0) as Data, decision(settings: $0.1)) },
                uniquingKeysWith: { first, _ in first })
        }
        let (adminDecisions, userDecisions) = (decisions(admin), decisions(user))
        var included = Set<Data>()
        var pem = ""
        for certificate in system + admin.map(\.0) + user.map(\.0) {
            let der = SecCertificateCopyData(certificate) as Data
            guard !included.contains(der),
                isIncluded(
                    isSystemAnchor: systemDER.contains(der), user: userDecisions[der], admin: adminDecisions[der])
            else { continue }
            included.insert(der)
            pem += self.pem(der: der)
        }
        // A CA chosen explicitly is trusted for that purpose, whatever the keychain says about it.
        for (index, der) in additionalCAs.enumerated() {
            guard SecCertificateCreateWithData(nil, der as CFData) != nil else {
                throw Failure.invalidCertificate(index: index)
            }
            if included.insert(der).inserted { pem += self.pem(der: der) }
        }
        return pem
    }

    /// Writes the bundle atomically to `url`, unless the file already holds exactly that, and returns it. Cheap
    /// enough to call for every new connection, so trust changes (a new corporate root, one marked Never Trust)
    /// apply without relaunching.
    @discardableResult
    public static func writeBundle(to url: URL, additionalCAs: [Data] = []) throws -> URL {
        let bundle = Data(try pemBundle(additionalCAs: additionalCAs).utf8)
        guard (try? Data(contentsOf: url)) != bundle else { return url }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bundle.write(to: url, options: .atomic)
        return url
    }

    /// One certificate as a PEM block (64-character base64 lines).
    public static func pem(der: Data) -> String {
        let base64 = der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return "-----BEGIN CERTIFICATE-----\n\(base64)\n-----END CERTIFICATE-----\n"
    }

    static func systemAnchors() throws -> [SecCertificate] {
        var anchors: CFArray?
        let status = SecTrustCopyAnchorCertificates(&anchors)
        guard status == errSecSuccess else { throw Failure.keychain(status) }
        return anchors as? [SecCertificate] ?? []
    }

    /// Where the bundle's certificates and trust settings come from: the keychain, or fixed ones in tests.
    struct TrustSource {
        var systemAnchors: () throws -> [SecCertificate]
        /// Every certificate with trust settings in a domain, with those settings.
        var settings: (SecTrustSettingsDomain) throws -> [(SecCertificate, [[String: Any]])]

        static var keychain: TrustSource {
            TrustSource(systemAnchors: TLSTrustStore.systemAnchors) { domain in
                var certificates: CFArray?
                let status = SecTrustSettingsCopyCertificates(domain, &certificates)
                if status == errSecNoTrustSettings { return [] }
                guard status == errSecSuccess else { throw Failure.keychain(status) }
                return (certificates as? [SecCertificate] ?? []).compactMap { certificate in
                    var settings: CFArray?
                    guard SecTrustSettingsCopyTrustSettings(certificate, domain, &settings) == errSecSuccess else {
                        return nil
                    }
                    return (certificate, settings as? [[String: Any]] ?? [])
                }
            }
        }
    }

    /// What one domain's trust settings say about a certificate.
    enum TrustDecision: Sendable, Hashable {
        /// Always trust (as a root).
        case trusted
        /// Never Trust.
        case denied
        /// No verdict here ("Use System Defaults", or settings for other uses): the next domain decides.
        case unspecified
    }

    /// Trust-settings semantics: an empty array means "always trust as root"; otherwise any Deny entry denies, and
    /// an entry whose result is TrustRoot/TrustAsRoot trusts it.
    static func decision(settings: [[String: Any]]) -> TrustDecision {
        if settings.isEmpty { return .trusted }
        let results = settings.map {
            ($0[kSecTrustSettingsResult as String] as? NSNumber)?.uint32Value
                ?? SecTrustSettingsResult.trustRoot.rawValue
        }
        if results.contains(SecTrustSettingsResult.deny.rawValue) { return .denied }
        if results.contains(SecTrustSettingsResult.trustRoot.rawValue)
            || results.contains(SecTrustSettingsResult.trustAsRoot.rawValue)
        {
            return .trusted
        }
        return .unspecified
    }

    /// macOS's precedence: the user's settings override the administrator's, which override the system default
    /// (system roots are trusted). So a system root the user or an administrator marked Never Trust is left out.
    static func isIncluded(isSystemAnchor: Bool, user: TrustDecision?, admin: TrustDecision?) -> Bool {
        for decision in [user, admin] {
            switch decision {
            case .trusted?: return true
            case .denied?: return false
            case .unspecified?, nil: continue
            }
        }
        return isSystemAnchor
    }
}
