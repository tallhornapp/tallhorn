import Foundation

/// A MongoDB connection string as editable parts (CONN-01/02): parse a pasted URI into form fields and print the
/// fields back, both ways, losslessly.
///
/// Options keep their original spelling, order and encoding unless edited, so unknown options survive a round
/// trip. Typed accessors (`replicaSet`, `tls`, …) read and write options case-insensitively.
public struct MongoURI: Hashable, Sendable {
    public struct Host: Hashable, Sendable {
        /// Host name, IPv4, IPv6 without brackets, or a (decoded) Unix socket path.
        public var name: String
        public var port: Int?

        public init(_ name: String, port: Int? = nil) {
            self.name = name
            self.port = port
        }

        var rendered: String {
            if name.hasSuffix(".sock") { return MongoURI.encode(name, allowing: []) }
            let host = name.contains(":") ? "[\(name)]" : name
            return port.map { "\(host):\($0)" } ?? host
        }
    }

    public struct Option: Hashable, Sendable {
        public var key: String
        /// The value as it appears in the URI (still percent-encoded).
        public var rawValue: String

        public init(key: String, rawValue: String) {
            self.key = key
            self.rawValue = rawValue
        }

        public var value: String { rawValue.removingPercentEncoding ?? rawValue }
    }

    public struct ParseError: Error, Hashable, Sendable, CustomStringConvertible {
        public var message: String
        public var description: String { message }
    }

    public var isSRV: Bool
    public var hosts: [Host]
    /// Decoded user name and password.
    public var username: String?
    public var password: String?
    /// The default authentication database (the URI path), decoded.
    public var database: String?
    public var options: [Option]

    public init(
        isSRV: Bool = false, hosts: [Host] = [Host("localhost", port: 27017)], username: String? = nil,
        password: String? = nil, database: String? = nil, options: [Option] = []
    ) {
        self.isSRV = isSRV
        self.hosts = hosts
        self.username = username
        self.password = password
        self.database = database
        self.options = options
    }

    // MARK: Parsing

    public init(parsing text: String) throws(ParseError) {
        let uri = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if uri.hasPrefix("mongodb+srv://") {
            isSRV = true
        } else if uri.hasPrefix("mongodb://") {
            isSRV = false
        } else {
            throw ParseError(
                message: String(
                    localized: "mongoURI.connectionStringsStartWith",
                    defaultValue: "Connection strings start with mongodb:// or mongodb+srv://."))
        }
        var rest = Substring(uri.dropFirst(isSRV ? 14 : 10))

        var query = ""
        if let q = rest.firstIndex(of: "?") {
            query = String(rest[rest.index(after: q)...])
            rest = rest[..<q]
        }
        var path: String?
        if let slash = rest.firstIndex(of: "/") {
            path = String(rest[rest.index(after: slash)...])
            rest = rest[..<slash]
        }
        username = nil
        password = nil
        if let at = rest.lastIndex(of: "@") {
            let userInfo = rest[..<at]
            rest = rest[rest.index(after: at)...]
            let parts = userInfo.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            username = try Self.decode(
                String(parts[0]), what: String(localized: "mongoURI.userName", defaultValue: "user name"))
            if parts.count == 2 {
                password = try Self.decode(
                    String(parts[1]), what: String(localized: "mongoURI.password", defaultValue: "password"))
            }
            if username?.isEmpty == true { username = nil }
        }

        hosts = try Self.parseHosts(String(rest))
        guard !hosts.isEmpty else {
            throw ParseError(
                message: String(
                    localized: "mongoURI.theConnectionStringHas", defaultValue: "The connection string has no host."))
        }
        if isSRV {
            guard hosts.count == 1, hosts[0].port == nil else {
                throw ParseError(
                    message: String(
                        localized: "mongoURI.mongodbSrvTakesExactly",
                        defaultValue: "mongodb+srv:// takes exactly one host name, without a port."))
            }
        }
        var decodedPath: String?
        if let path {
            decodedPath = try Self.decode(
                path, what: String(localized: "mongoURI.databaseName", defaultValue: "database name"))
        }
        database = decodedPath?.isEmpty == false ? decodedPath : nil

        var parsed: [Option] = []
        var seen = Set<String>()
        // "&" only, like libmongoc: a ";" would be a separator here but part of a value there, so the options shown
        // and the ones used could differ.
        for pair in query.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard kv.count == 2, !kv[0].isEmpty else {
                throw ParseError(
                    message: String(
                        localized: "mongoURI.anOptionNeedsA", defaultValue: "An option needs a value (key=value)."))
            }
            // libmongoc keeps the last of repeated options while the form shows the first; with `tls=true&tls=false`
            // the form would say TLS is on for a plaintext connection. Repeats (including tls/ssl aliases) are refused.
            let canonical = Self.canonicalOptionKey(String(kv[0]))
            // readPreferenceTags is the one option meant to repeat (an ordered fallback list).
            guard canonical == "readpreferencetags" || seen.insert(canonical).inserted else {
                throw ParseError(
                    message: String(
                        localized: "mongoURI.theOptionAppearsMore",
                        defaultValue: "The option “\(String(kv[0]))” appears more than once."))
            }
            let option = Option(key: String(kv[0]), rawValue: String(kv[1]))
            // A boolean libmongoc can't read fails the connection there; refusing it here keeps the form from showing
            // a value the connection won't have.
            if Self.strictBoolKeys.contains(canonical), !option.value.isEmpty, Self.libmongocBool(option.value) == nil {
                throw ParseError(
                    message: String(
                        localized: "mongoURI.optionMustBeTrueOrFalse",
                        defaultValue: "The option “\(option.key)” must be true or false."))
            }
            parsed.append(option)
        }
        options = parsed
    }

    /// Lowercased, with the legacy `ssl` spellings mapped to their `tls` equivalents (libmongoc's aliases, plus other
    /// drivers' spellings, which count as repeats too).
    static func canonicalOptionKey(_ key: String) -> String {
        let lower = key.lowercased()
        switch lower {
        case "ssl": return "tls"
        case "sslallowinvalidcertificates": return "tlsallowinvalidcertificates"
        case "sslallowinvalidhostnames": return "tlsallowinvalidhostnames"
        case "sslcafile", "sslcertificateauthorityfile": return "tlscafile"
        case "sslpemkeyfile", "sslclientcertificatekeyfile": return "tlscertificatekeyfile"
        case "sslpemkeypassword", "sslclientcertificatekeypassword": return "tlscertificatekeyfilepassword"
        default: return lower
        }
    }

    /// libmongoc 2.5.5's boolean options (`mongoc_uri_option_is_bool`), canonical and lowercased. A value it can't
    /// read is an error there, except for `enableOverloadRetargeting`, which it skips.
    static let strictBoolKeys: Set<String> = [
        "canonicalizehostname", "directconnection", "journal", "retryreads", "retrywrites", "safe",
        "serverselectiontryonce", "tls", "tlsinsecure", "tlsallowinvalidcertificates", "tlsallowinvalidhostnames",
        "tlsdisablecertificaterevocationcheck", "tlsdisableocspendpointcheck", "loadbalanced",
    ]

    /// A boolean option's value as libmongoc 2.5.5 reads it (`mongoc_uri_apply_options`): `true` and `false` in any
    /// case, plus the deprecated `1`, `yes`, `y`, `t` (any case) and `0`, `-1`, `no`, `n`, `f` (`no`, `n` and `f` in
    /// lowercase only). Anything else is nil: libmongoc refuses it.
    static func libmongocBool(_ value: String) -> Bool? {
        // libmongoc compares with strcasecmp, which folds ASCII letters only.
        guard value.unicodeScalars.allSatisfy(\.isASCII) else { return nil }
        switch value.lowercased() {
        case "true", "1", "yes", "y", "t": return true
        case "false", "0", "-1": return false
        default: break
        }
        switch value {
        case "no", "n", "f": return false
        default: return nil
        }
    }

    private static func parseHosts(_ list: String) throws(ParseError) -> [Host] {
        guard !list.isEmpty else { return [] }
        var hosts: [Host] = []
        for part in list.split(separator: ",", omittingEmptySubsequences: false) {
            hosts.append(try parseHost(String(part)))
        }
        return hosts
    }

    private static func parseHost(_ entry: String) throws(ParseError) -> Host {
        if entry.hasSuffix(".sock") {
            return Host(try decode(entry, what: String(localized: "mongoURI.socketPath", defaultValue: "socket path")))
        }
        var name = entry
        var portText: String?
        if entry.hasPrefix("[") {
            guard let close = entry.firstIndex(of: "]") else {
                throw ParseError(
                    message: String(
                        localized: "mongoURI.theIpv6AddressIs",
                        defaultValue: "The IPv6 address “\(entry)” is missing “]”."))
            }
            name = String(entry[entry.index(after: entry.startIndex)..<close])
            let after = entry[entry.index(after: close)...]
            if after.hasPrefix(":") { portText = String(after.dropFirst()) }
        } else if let colon = entry.lastIndex(of: ":") {
            name = String(entry[..<colon])
            portText = String(entry[entry.index(after: colon)...])
        }
        guard !name.isEmpty else {
            throw ParseError(message: String(localized: "mongoURI.aHostNameIs", defaultValue: "A host name is empty."))
        }
        // No host name has a space; one typed by mistake otherwise only fails later, as a host that can't be found.
        guard !name.contains(where: \.isWhitespace) else {
            throw ParseError(
                message: String(
                    localized: "mongoURI.hostNameHasASpace", defaultValue: "The host name “\(name)” contains a space."))
        }
        guard let portText else { return Host(name) }
        guard let port = Int(portText), (1...65_535).contains(port) else {
            throw ParseError(
                message: String(
                    localized: "mongoURI.isntAValidPort", defaultValue: "“\(portText)” isn't a valid port (1–65535)."))
        }
        return Host(name, port: port)
    }

    private static func decode(_ text: String, what: String) throws(ParseError) -> String {
        guard let decoded = text.removingPercentEncoding else {
            throw ParseError(
                message: String(
                    localized: "mongoURI.theContainsAnInvalid",
                    defaultValue: "The \(what) contains an invalid % escape."))
        }
        return decoded
    }

    // MARK: Printing

    /// The connection string, with user name and password percent-encoded.
    public var string: String {
        var result = isSRV ? "mongodb+srv://" : "mongodb://"
        if let username {
            result += Self.encode(username, allowing: Self.userInfoAllowed)
            if let password { result += ":" + Self.encode(password, allowing: Self.userInfoAllowed) }
            result += "@"
        }
        result += hosts.map(\.rendered).joined(separator: ",")
        if database != nil || !options.isEmpty { result += "/" }
        if let database { result += Self.encode(database, allowing: Self.userInfoAllowed) }
        if !options.isEmpty { result += "?" + options.map { "\($0.key)=\($0.rawValue)" }.joined(separator: "&") }
        return result
    }

    /// The same URI without a password (safe to display and store).
    public var redacted: MongoURI {
        var copy = self
        copy.password = nil
        return copy
    }

    /// Percent-encodes a user name or password for the user-info part of a URI.
    public static func encodeUserInfo(_ text: String) -> String { encode(text, allowing: userInfoAllowed) }

    static let userInfoAllowed = CharacterSet()  // encode every reserved character: always safe for drivers
    static let optionValueAllowed = CharacterSet(charactersIn: ":,")

    /// RFC 3986 unreserved characters plus `extra` pass through; everything else is percent-encoded.
    static func encode(_ text: String, allowing extra: CharacterSet) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
            .union(extra)
        return text.addingPercentEncoding(withAllowedCharacters: allowed) ?? text
    }

    // MARK: Options

    /// The decoded value of the first option named `key` (case-insensitive), or nil.
    public func option(_ key: String) -> String? {
        options.first { $0.key.caseInsensitiveCompare(key) == .orderedSame }?.value
    }

    /// Sets (or with nil/empty, removes) an option, keeping its position and spelling when it already exists.
    public mutating func setOption(_ key: String, _ value: String?) {
        let matches = { (option: Option) in option.key.caseInsensitiveCompare(key) == .orderedSame }
        guard let value, !value.isEmpty else {
            options.removeAll(where: matches)
            return
        }
        let raw = Self.encode(value, allowing: Self.optionValueAllowed)
        if let index = options.firstIndex(where: matches) {
            options[index].rawValue = raw
            var isFirst = true
            options.removeAll { option in  // later duplicates would override the edited value
                guard matches(option) else { return false }
                defer { isFirst = false }
                return !isFirst
            }
        } else {
            options.append(Option(key: key, rawValue: raw))
        }
    }

    /// Read like libmongoc: an empty value is ignored there (so an SRV URI keeps TLS on), and `yes` or `1` are true.
    private func bool(_ key: String) -> Bool? {
        guard let value = option(key), !value.isEmpty else { return nil }
        return Self.libmongocBool(value)
    }

    private mutating func setBool(_ key: String, _ value: Bool?) {
        setOption(key, value.map { $0 ? "true" : "false" })
    }

    private func int(_ key: String) -> Int? { option(key).flatMap { Int($0) } }

    public var replicaSet: String? {
        get { option("replicaSet") }
        set { setOption("replicaSet", newValue) }
    }

    public var authSource: String? {
        get { option("authSource") }
        set { setOption("authSource", newValue) }
    }

    public var authMechanism: AuthMechanism? {
        get { option("authMechanism").flatMap(AuthMechanism.init(rawValue:)) }
        set { setOption("authMechanism", newValue?.rawValue) }
    }

    public var readPreference: ReadPreference? {
        get { option("readPreference").flatMap(ReadPreference.init(rawValue:)) }
        set { setOption("readPreference", newValue?.rawValue) }
    }

    public var directConnection: Bool? {
        get { bool("directConnection") }
        set { setBool("directConnection", newValue) }
    }

    public var appName: String? {
        get { option("appName") }
        set { setOption("appName", newValue) }
    }

    public var connectTimeoutMS: Int? {
        get { int("connectTimeoutMS") }
        set { setOption("connectTimeoutMS", newValue.map(String.init)) }
    }

    public var serverSelectionTimeoutMS: Int? {
        get { int("serverSelectionTimeoutMS") }
        set { setOption("serverSelectionTimeoutMS", newValue.map(String.init)) }
    }

    public var socketTimeoutMS: Int? {
        get { int("socketTimeoutMS") }
        set { setOption("socketTimeoutMS", newValue.map(String.init)) }
    }

    /// `tls` (or its legacy alias `ssl`). SRV URIs default to TLS on.
    public var tls: Bool? {
        get { bool("tls") ?? bool("ssl") }
        set {
            setOption("ssl", nil)
            setBool("tls", newValue)
        }
    }

    /// Whether the connection is encrypted, as the driver decides it: `tls` when it's set, else on for SRV and
    /// whenever another TLS option is present (the driver turns TLS on for those by itself, so
    /// `?tlsAllowInvalidCertificates=true` alone is an encrypted connection nobody verifies).
    public var usesTLS: Bool { tls ?? (isSRV || Self.tlsImplyingOptions.contains { option($0) != nil }) }

    /// The options libmongoc's `mongoc_uri_get_tls` takes as "TLS is on", with their legacy spellings.
    static let tlsImplyingOptions = [
        "tlsCAFile", "tlsCertificateKeyFile", "tlsCertificateKeyFilePassword", "tlsAllowInvalidCertificates",
        "tlsAllowInvalidHostnames", "tlsInsecure", "tlsDisableOCSPEndpointCheck",
        "tlsDisableCertificateRevocationCheck", "sslCertificateAuthorityFile", "sslClientCertificateKeyFile",
        "sslClientCertificateKeyPassword", "sslAllowInvalidCertificates", "sslAllowInvalidHostnames",
    ]

    /// `tlsCAFile` (or its legacy alias `sslCertificateAuthorityFile`).
    public var tlsCAFile: String? {
        get { option("tlsCAFile") ?? option("sslCertificateAuthorityFile") }
        set {
            setOption("sslCertificateAuthorityFile", nil)
            setOption("tlsCAFile", newValue)
        }
    }

    /// A client certificate and its key (PEM), for TLS client authentication.
    public var tlsCertificateKeyFile: String? {
        get { option("tlsCertificateKeyFile") ?? option("sslClientCertificateKeyFile") }
        set {
            setOption("sslClientCertificateKeyFile", nil)
            setOption("tlsCertificateKeyFile", newValue)
        }
    }

    /// The path of a file this connection string names, decoded.
    public func path(of file: ConnectionFile) -> String? {
        switch file {
        case .certificateAuthority: tlsCAFile
        case .clientCertificate: tlsCertificateKeyFile
        }
    }

    /// Names (or with nil, removes) a file.
    public mutating func setPath(_ path: String?, of file: ConnectionFile) {
        switch file {
        case .certificateAuthority: tlsCAFile = path
        case .clientCertificate: tlsCertificateKeyFile = path
        }
    }

    /// Every file path the connection string names, in `ConnectionFile` order.
    public var filePaths: [String] { ConnectionFile.allCases.compactMap { path(of: $0) } }

    // The setters remove the legacy spelling too: left behind, it would keep the check off whatever the form says.
    public var tlsAllowInvalidCertificates: Bool {
        get { bool("tlsAllowInvalidCertificates") ?? bool("sslAllowInvalidCertificates") ?? false }
        set {
            setOption("sslAllowInvalidCertificates", nil)
            setBool("tlsAllowInvalidCertificates", newValue ? true : nil)
        }
    }

    public var tlsAllowInvalidHostnames: Bool {
        get { bool("tlsAllowInvalidHostnames") ?? bool("sslAllowInvalidHostnames") ?? false }
        set {
            setOption("sslAllowInvalidHostnames", nil)
            setBool("tlsAllowInvalidHostnames", newValue ? true : nil)
        }
    }

    /// Whether any option turns off part of TLS verification (certificates, host names, revocation), under any
    /// spelling. Such connections can be impersonated by anyone on the network path.
    public var weakensTLS: Bool {
        usesTLS
            && [
                "tlsInsecure", "tlsAllowInvalidCertificates", "tlsAllowInvalidHostnames", "sslAllowInvalidCertificates",
                "sslAllowInvalidHostnames", "tlsDisableOCSPEndpointCheck", "tlsDisableCertificateRevocationCheck",
            ].contains { bool($0) == true }
    }

    /// Options the form doesn't have a dedicated field for (CONN-02 "extra options").
    public var extraOptions: [Option] {
        options.filter { option in !Self.formKeys.contains { $0.caseInsensitiveCompare(option.key) == .orderedSame } }
    }

    /// Options the form shows, under every spelling it reads.
    static let formKeys = [
        "replicaSet", "authSource", "authMechanism", "readPreference", "directConnection", "appName",
        "connectTimeoutMS", "serverSelectionTimeoutMS", "socketTimeoutMS", "tls", "ssl", "tlsCAFile",
        "sslCertificateAuthorityFile", "tlsCertificateKeyFile", "sslClientCertificateKeyFile",
        "tlsAllowInvalidCertificates", "sslAllowInvalidCertificates", "tlsAllowInvalidHostnames",
        "sslAllowInvalidHostnames",
    ]

    /// The host list for display: "cluster0.example.net" or "a:27017, b:27017".
    public var displayHosts: String { hosts.map(\.rendered).joined(separator: ", ") }
}

/// A file a connection string names. OpenSSL reads it when the connection opens, so under the App Sandbox Bison needs
/// the user's grant for it, kept as a security-scoped bookmark (CONN-04).
public enum ConnectionFile: CaseIterable, Sendable, Hashable {
    /// `tlsCAFile` (legacy `sslCertificateAuthorityFile`): the certificate authorities to trust.
    case certificateAuthority
    /// `tlsCertificateKeyFile` (legacy `sslClientCertificateKeyFile`): a client certificate and its key.
    case clientCertificate
}

/// Authentication mechanisms Bison supports in the MVP (CONN-03), plus the ones arriving in v1.0 (CONN-10/11).
public enum AuthMechanism: String, CaseIterable, Sendable, Hashable {
    case scramSHA256 = "SCRAM-SHA-256"
    case scramSHA1 = "SCRAM-SHA-1"
    case x509 = "MONGODB-X509"
    case aws = "MONGODB-AWS"
    case oidc = "MONGODB-OIDC"
    case plain = "PLAIN"

    public var displayName: String {
        switch self {
        case .scramSHA256: "SCRAM-SHA-256"
        case .scramSHA1: "SCRAM-SHA-1"
        case .x509: "X.509"
        case .aws: "AWS IAM"
        case .oidc: "OIDC"
        case .plain: "LDAP (PLAIN)"
        }
    }
}

public enum ReadPreference: String, CaseIterable, Sendable, Hashable {
    case primary, primaryPreferred, secondary, secondaryPreferred, nearest

    public var displayName: String {
        switch self {
        case .primary: String(localized: "mongoURI.primary", defaultValue: "Primary")
        case .primaryPreferred: String(localized: "mongoURI.primaryPreferred", defaultValue: "Primary Preferred")
        case .secondary: String(localized: "mongoURI.secondary", defaultValue: "Secondary")
        case .secondaryPreferred: String(localized: "mongoURI.secondaryPreferred", defaultValue: "Secondary Preferred")
        case .nearest: String(localized: "mongoURI.nearest", defaultValue: "Nearest")
        }
    }
}
