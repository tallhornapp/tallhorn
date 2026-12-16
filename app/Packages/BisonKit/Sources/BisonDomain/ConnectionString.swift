/// Credential handling for MongoDB connection strings.
///
/// Passwords are stored in the Keychain, never in the app database: before saving, the password is
/// cut out of the URI (leaving a template with just the username), and put back right before
/// connecting. The password is kept exactly as written — still percent-encoded — so the round trip
/// is lossless.
public enum ConnectionString {
    /// Splits `mongodb://user:p%40ss@host/db` into `mongodb://user@host/db` and `p%40ss`.
    /// URIs without a password are returned unchanged with a nil password.
    public static func extractingPassword(from uri: String) -> (template: String, password: String?) {
        guard let parts = userInfoParts(uri), let colon = parts.userInfo.firstIndex(of: ":") else {
            return (uri, nil)
        }
        let user = parts.userInfo[..<colon]
        let password = String(parts.userInfo[parts.userInfo.index(after: colon)...])
        return (parts.prefix + user + "@" + parts.rest, password)
    }

    /// Puts a password back into a template produced by `extractingPassword(from:)`.
    /// A template without a username (or that already has a password) is returned unchanged.
    public static func insertingPassword(_ password: String, into template: String) -> String {
        guard let parts = userInfoParts(template), !parts.userInfo.contains(":") else { return template }
        return parts.prefix + parts.userInfo + ":" + password + "@" + parts.rest
    }

    /// The username in the URI's user info, if any (still percent-encoded).
    public static func username(in uri: String) -> String? {
        guard let parts = userInfoParts(uri) else { return nil }
        let user = parts.userInfo.prefix { $0 != ":" }
        return user.isEmpty ? nil : String(user)
    }

    /// `scheme://` + userInfo + `@` + rest. User info can't contain unescaped `/` or `@` (the spec
    /// requires percent-encoding), so it ends at the last `@` before the first `/`.
    private static func userInfoParts(_ uri: String) -> (prefix: Substring, userInfo: Substring, rest: Substring)? {
        guard let scheme = uri.range(of: "://") else { return nil }
        let afterScheme = uri[scheme.upperBound...]
        let authorityEnd = afterScheme.firstIndex(of: "/") ?? afterScheme.endIndex
        guard let at = afterScheme[..<authorityEnd].lastIndex(of: "@") else { return nil }
        return (uri[..<scheme.upperBound], afterScheme[..<at], afterScheme[afterScheme.index(after: at)...])
    }

    // MARK: - Secret options

    /// Option values that are secrets, like the password: stored in the Keychain, shown and saved as `maskedValue`.
    /// `authMechanismProperties` counts when it carries an AWS session token.
    public static func isSecretOption(key: String, value: String) -> Bool {
        switch key.lowercased() {
        case "tlscertificatekeyfilepassword", "sslclientcertificatekeypassword", "tlscertificatekeypassword":
            true
        case "authmechanismproperties":
            value.removingPercentEncoding?.uppercased().contains("AWS_SESSION_TOKEN") ?? true
        default:
            false
        }
    }

    /// What a secret option's value is replaced with in saved and displayed URIs. Saving a URI that still holds it
    /// keeps the stored value.
    public static let maskedValue = "********"

    /// Whether a raw (percent-encoded) option value is the mask. Compared decoded: rewriting an option encodes `*` as
    /// `%2A`, and that must still mean "the stored value", never become the secret itself.
    static func isMasked(_ rawValue: some StringProtocol) -> Bool {
        (rawValue.removingPercentEncoding ?? String(rawValue)) == maskedValue
    }

    /// Splits secret option values out of `uri`: the template has `maskedValue` in their place. Values that are
    /// already masked (in any encoding) aren't returned: they're kept as stored.
    public static func extractingSecretOptions(from uri: String) -> (template: String, secrets: [String: String]) {
        guard let question = uri.firstIndex(of: "?") else { return (uri, [:]) }
        var secrets: [String: String] = [:]
        let pairs = uri[uri.index(after: question)...].split(separator: "&", omittingEmptySubsequences: false).map {
            pair -> String in
            let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { return String(pair) }
            // A masked value is written back as the plain mask, so the stored value is found again by key.
            if isMasked(parts[1]) { return parts[0] + "=" + maskedValue }
            guard isSecretOption(key: parts[0], value: parts[1]) else { return String(pair) }
            secrets[parts[0].lowercased()] = parts[1]
            return parts[0] + "=" + maskedValue
        }
        return (String(uri[..<question]) + "?" + pairs.joined(separator: "&"), secrets)
    }

    /// Masked secret options in `template` that `secrets` has a value for, filled in (right before connecting).
    public static func insertingSecretOptions(_ secrets: [String: String], into template: String) -> String {
        guard !secrets.isEmpty, let question = template.firstIndex(of: "?") else { return template }
        let pairs = template[template.index(after: question)...].split(separator: "&", omittingEmptySubsequences: false)
            .map { pair -> String in
                let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
                guard parts.count == 2, isMasked(parts[1]), let secret = secrets[parts[0].lowercased()] else {
                    return String(pair)
                }
                return parts[0] + "=" + secret
            }
        return String(template[..<question]) + "?" + pairs.joined(separator: "&")
    }

    /// The keys of masked secret options in `template` (lowercased).
    public static func maskedSecretKeys(in template: String) -> Set<String> {
        guard let question = template.firstIndex(of: "?") else { return [] }
        return Set(
            template[template.index(after: question)...].split(separator: "&").compactMap { pair in
                let parts = pair.split(separator: "=", maxSplits: 1)
                return parts.count == 2 && isMasked(parts[1]) ? parts[0].lowercased() : nil
            })
    }

    /// The form a URI is saved and shown in: no password, secret options masked.
    public static func storedTemplate(from uri: String) -> String {
        extractingSecretOptions(from: extractingPassword(from: uri).template).template
    }
}
