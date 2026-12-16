import CMongo

/// What libmongoc makes of connection string options. It reads the ones it supports and ignores the rest with only a
/// log warning, as the connection string spec says, so a typo (`retryWrite=true`) would quietly do nothing.
public enum URIOptions {
    /// Options libmongoc parses on its own path rather than by type (mongoc-uri.c, `mongoc_uri_apply_options`).
    private static let specialOptions: Set<String> = [
        "w", "readpreferencetags", "authmechanism", "authsource", "readconcernlevel", "gssapiservicename",
        "srvservicename", "authmechanismproperties", "appname", "compressors", "servermonitoringmode",
    ]

    /// The options people type, as the MongoDB documentation spells them: what a misspelling is compared with.
    public static let documentedNames = [
        "appName", "authMechanism", "authMechanismProperties", "authSource", "compressors", "connectTimeoutMS",
        "directConnection", "heartbeatFrequencyMS", "journal", "loadBalanced", "localThresholdMS", "maxPoolSize",
        "maxStalenessSeconds", "readConcernLevel", "readPreference", "readPreferenceTags", "replicaSet", "retryReads",
        "retryWrites", "serverMonitoringMode", "serverSelectionTimeoutMS", "serverSelectionTryOnce", "socketTimeoutMS",
        "srvMaxHosts", "srvServiceName", "tls", "tlsAllowInvalidCertificates", "tlsAllowInvalidHostnames", "tlsCAFile",
        "tlsCertificateKeyFile", "tlsCertificateKeyFilePassword", "tlsDisableCertificateRevocationCheck",
        "tlsDisableOCSPEndpointCheck", "tlsInsecure", "w", "waitQueueTimeoutMS", "wTimeoutMS", "zlibCompressionLevel",
    ]

    /// Whether libmongoc reads `name` (any case).
    public static func isSupported(_ name: String) -> Bool {
        let key = name.lowercased()
        if specialOptions.contains(key) { return true }
        // Asked without the deprecated `canonicalizeHostname`, which libmongoc logs a warning for on every check.
        guard key != "canonicalizehostname" else { return true }
        return mongoc_uri_option_is_int32(key) || mongoc_uri_option_is_bool(key) || mongoc_uri_option_is_utf8(key)
    }

    /// The documented option `name` is most likely a misspelling of: at most two edits away, ignoring case.
    public static func suggestion(for name: String) -> String? {
        let typed = Array(name.lowercased())
        let scored = documentedNames.map { candidate in
            (candidate, editDistance(typed, Array(candidate.lowercased())))
        }
        guard let best = scored.min(by: { $0.1 < $1.1 }), best.1 <= 2, best.1 < typed.count else { return nil }
        return best.0
    }

    /// Levenshtein distance.
    static func editDistance(_ a: [Character], _ b: [Character]) -> Int {
        guard !a.isEmpty else { return b.count }
        guard !b.isEmpty else { return a.count }
        var previous = Array(0...b.count)
        for (i, x) in a.enumerated() {
            var current = [i + 1] + Array(repeating: 0, count: b.count)
            for (j, y) in b.enumerated() {
                current[j + 1] = Swift.min(previous[j + 1] + 1, current[j] + 1, previous[j] + (x == y ? 0 : 1))
            }
            previous = current
        }
        return previous[b.count]
    }
}
