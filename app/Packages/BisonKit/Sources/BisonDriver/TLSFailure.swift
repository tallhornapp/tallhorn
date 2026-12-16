import BisonDomain
import MongoCore
import SuiteCore

/// Why a TLS connection failed, read from libmongoc's words (OpenSSL's certificate check, its handshake, setting up the
/// client certificate), so each cause gets its own next step (QA F-M2-6: every TLS failure said to choose a CA file).
enum TLSFailure: Equatable {
    /// The server never answered the handshake: it most likely doesn't use TLS.
    case notTLSServer
    /// The certificate is for another host name or address.
    case hostMismatch
    /// No certificate authority this Mac trusts signed it (self-signed, private CA).
    case untrustedCA
    /// Expired, or not valid yet.
    case expired
    /// The client certificate (or the CA file) couldn't be loaded: a wrong file or password.
    case clientSetup
    /// Some other handshake failure.
    case other

    /// Nil when `message` isn't about TLS. libmongoc wraps a monitor's failure in its server selection error
    /// ("No suitable servers found: … [TLS handshake failed: …]"), so the cause is looked for anywhere in it.
    init?(message: String) {
        let text = message.lowercased()
        if text.contains("failed to create tls stream") || text.contains("failed initialize tls state") {
            self = .clientSetup
            return
        }
        guard let handshake = text.range(of: "tls handshake failed") else { return nil }
        let cause = text[handshake.upperBound...]
        if let code = Self.verifyCode(in: cause) {
            switch code {
            case 62, 64: self = .hostMismatch
            case 2, 18, 19, 20, 21: self = .untrustedCA
            case 9, 10: self = .expired
            default: self = .other
            }
        } else if cause.contains("failed certificate verification") {
            // The chain verified, the host name check didn't.
            self = .hostMismatch
        } else if ["timed out", "wrong version number", "unexpected eof", "connection reset", "packet length too long"]
            .contains(where: cause.contains)
        {
            self = .notTLSServer
        } else {
            self = .other
        }
    }

    /// OpenSSL's `X509_V_ERR_*` code in "certificate verify failed (20): unable to get local issuer certificate".
    private static func verifyCode(in text: Substring) -> Int? {
        guard let marker = text.range(of: "certificate verify failed (") else { return nil }
        return Int(text[marker.upperBound...].prefix { $0.isNumber })
    }

    /// The problem to show for a connection to `host`, keeping libmongoc's words as the details.
    func problem(host: String, uri: MongoURI, error: MongoError) -> Problem {
        let title = String(
            localized: "connectionTester.theTlsHandshakeWith", defaultValue: "The TLS handshake with \(host) failed")
        let message: String
        let suggestion: String
        switch self {
        case .notTLSServer:
            message = String(
                localized: "tlsFailure.noAnswer", defaultValue: "The server didn't answer the TLS handshake.")
            suggestion = String(
                localized: "tlsFailure.noAnswerSuggestion",
                defaultValue: "If the server doesn't use TLS, turn TLS off in the connection settings.")
        case .hostMismatch:
            message = String(
                localized: "tlsFailure.hostMismatch", defaultValue: "The server's certificate isn't for “\(host)”.")
            suggestion = String(
                localized: "tlsFailure.hostMismatchSuggestion",
                defaultValue:
                    "Connect with the host name on the certificate. If you trust this server, turn on Allow invalid host names in the TLS settings."
            )
        case .untrustedCA:
            message = String(
                localized: "tlsFailure.untrustedCA",
                defaultValue: "The server's certificate isn't signed by a certificate authority this Mac trusts.")
            suggestion = String(
                localized: "connectionTester.ifTheServerUses",
                defaultValue: "If the server uses a private CA, choose its CA file in the TLS settings.")
        case .expired:
            message = String(
                localized: "tlsFailure.expired",
                defaultValue: "The server's certificate has expired or isn't valid yet.")
            suggestion = String(
                localized: "tlsFailure.expiredSuggestion",
                defaultValue: "Renew the certificate on the server, or check this Mac's date and time.")
        case .clientSetup:
            message = String(
                localized: "tlsFailure.clientSetup",
                defaultValue: "Tallhorn couldn't use the certificate files in the TLS settings.")
            suggestion = String(
                localized: "tlsFailure.clientSetupSuggestion",
                defaultValue: "Check the client certificate file and its password, and the CA file.")
        case .other:
            message = error.message
            suggestion =
                uri.usesTLS
                ? String(
                    localized: "connectionTester.ifTheServerUses",
                    defaultValue: "If the server uses a private CA, choose its CA file in the TLS settings.")
                : String(
                    localized: "connectionTester.theServerMayRequire",
                    defaultValue: "The server may require TLS: turn TLS on in the connection settings.")
        }
        return Problem(title: title, message: message, recoverySuggestion: suggestion, details: error.description)
    }
}
