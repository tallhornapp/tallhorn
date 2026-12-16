import Foundation

/// A minimal, pure reader for OpenSSH client config (`~/.ssh/config`): `Host` blocks with `*`/`?` wildcards and
/// `!` negation, and the `HostName`, `User`, `Port`, `IdentityFile`, `ProxyJump` and `ProxyCommand` options.
///
/// It only parses text; the app reads the file through a security-scoped bookmark. Like `ssh`, the first value
/// obtained for an option wins and `IdentityFile` accumulates. `Match` blocks never apply and `Include` is ignored,
/// because following either would need files or commands the sandbox doesn't grant; `unsupportedDirectives` says
/// when a file has them, or other lines that would change where or how `ssh` connects, so the app can tell the user
/// instead of ignoring them silently.
public struct SSHConfigFile: Sendable, Hashable {
    struct Option: Sendable, Hashable {
        let keyword: String  // lowercased
        let arguments: [String]
    }

    struct Block: Sendable, Hashable {
        /// `nil` for options before the first `Host` (they apply to every host) and for `Match` blocks (see
        /// `isMatchBlock`).
        let patterns: [String]?
        let isMatchBlock: Bool
        var options: [Option] = []
    }

    private(set) var blocks: [Block]

    /// Directives this reader doesn't follow although they change where or how `ssh` connects, spelled as in
    /// `ssh_config(5)`, in the order they first appear, each once: `Include` and `Match` (other files, conditions),
    /// `HostKeyAlias`, `CanonicalizeHostname` (unless `no`), `AddressFamily` (unless `any`), `BindAddress` and
    /// `BindInterface`. Wherever they appear: `Include` and `Match` could concern any host. `ProxyJump` and
    /// `ProxyCommand` aren't listed: a host that needs them can't be reached at all (`SSHConfigHost.requiresProxy`).
    public private(set) var unsupportedDirectives: [String]

    public init(parsing text: String) {
        var blocks = [Block(patterns: nil, isMatchBlock: false)]
        var unsupported: [String] = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            guard let (keyword, arguments) = Self.parse(line: String(rawLine)) else { continue }
            if let directive = Self.unsupportedDirective(keyword, arguments), !unsupported.contains(directive) {
                unsupported.append(directive)
            }
            switch keyword {
            case "host": blocks.append(Block(patterns: arguments, isMatchBlock: false))
            case "match": blocks.append(Block(patterns: nil, isMatchBlock: true))
            default: blocks[blocks.count - 1].options.append(Option(keyword: keyword, arguments: arguments))
            }
        }
        self.blocks = blocks
        unsupportedDirectives = unsupported
    }

    /// The name of a directive `ssh` would follow and this reader doesn't, as `ssh_config(5)` spells it; nil for one
    /// it follows, or one that changes nothing about where or how to connect.
    static func unsupportedDirective(_ keyword: String, _ arguments: [String]) -> String? {
        let value = arguments.first?.lowercased()
        switch keyword {
        case "include": return "Include"
        case "match": return "Match"
        case "hostkeyalias": return "HostKeyAlias"
        case "canonicalizehostname": return value == "no" ? nil : "CanonicalizeHostname"
        case "addressfamily": return value == "any" ? nil : "AddressFamily"
        case "bindaddress": return "BindAddress"
        case "bindinterface": return "BindInterface"
        default: return nil
        }
    }

    /// Concrete host aliases (no wildcards, no negation) in file order, without duplicates: what the app offers.
    public var hostAliases: [String] {
        var seen = Set<String>()
        return blocks.flatMap { $0.patterns ?? [] }.filter { pattern in
            !Self.isPattern(pattern) && seen.insert(pattern.lowercased()).inserted
        }
    }

    /// Whether a `Host` line names `host` itself, not only through a wildcard: otherwise the name typed is no alias of
    /// this file's, and connecting looks it up as a host name (with whatever wildcard blocks add).
    public func hasHostEntry(for host: String) -> Bool {
        blocks.contains { block in
            guard let patterns = block.patterns else { return false }
            let names = patterns.contains { !Self.isPattern($0) && $0.caseInsensitiveCompare(host) == .orderedSame }
            return names && Self.applies(block, to: host)
        }
    }

    /// A `Host` pattern with a wildcard or a negation, rather than a concrete name.
    private static func isPattern(_ pattern: String) -> Bool { pattern.contains(where: { "*?!".contains($0) }) }

    /// The effective settings for `alias`, applying every matching block in order (first value wins).
    ///
    /// `homeDirectory` expands `~` and `%d`; `localUser` expands `%u`. `%h`, `%r`, `%p`, `%n` and `%%` expand as in
    /// `ssh`.
    public func resolve(_ alias: String, homeDirectory: String? = nil, localUser: String? = nil) -> SSHConfigHost {
        var hostName: String?
        var user: String?
        var port: Int?
        var identityFiles: [String] = []
        var proxyJump: String?
        var proxyCommand: String?
        for block in blocks where Self.applies(block, to: alias) {
            for option in block.options {
                guard let first = option.arguments.first else { continue }
                switch option.keyword {
                case "hostname": hostName = hostName ?? first
                case "user": user = user ?? first
                case "port": port = port ?? Int(first).flatMap { (1...65_535).contains($0) ? $0 : nil }
                case "identityfile": identityFiles.append(first)
                case "proxyjump": proxyJump = proxyJump ?? first
                case "proxycommand": proxyCommand = proxyCommand ?? option.arguments.joined(separator: " ")
                default: break
                }
            }
        }
        let resolvedHost = hostName.map { Self.expand($0, tokens: ["h": alias, "n": alias]) } ?? alias
        var tokens = ["h": resolvedHost, "n": alias, "p": String(port ?? 22)]
        if let user { tokens["r"] = user }
        if let localUser { tokens["u"] = localUser }
        if let homeDirectory { tokens["d"] = homeDirectory }
        return SSHConfigHost(
            alias: alias, hostName: resolvedHost, user: user, port: port,
            identityFiles: identityFiles.map { Self.expandPath($0, tokens: tokens, homeDirectory: homeDirectory) },
            proxyJump: proxyJump?.lowercased() == "none" ? nil : proxyJump,
            proxyCommand: proxyCommand?.lowercased() == "none" ? nil : proxyCommand)
    }

    // MARK: - Parsing

    /// `Keyword arguments…` or `Keyword=arguments…`; `nil` for blank lines and comments.
    static func parse(line: String) -> (keyword: String, arguments: [String])? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { return nil }
        guard let end = trimmed.firstIndex(where: { $0 == " " || $0 == "\t" || $0 == "=" }) else {
            return (trimmed.lowercased(), [])
        }
        let keyword = trimmed[..<end].lowercased()
        var rest = trimmed[end...].drop { $0 == " " || $0 == "\t" }
        if rest.first == "=" { rest = rest.dropFirst().drop { $0 == " " || $0 == "\t" } }
        return (keyword, tokenize(String(rest)))
    }

    /// Whitespace-separated arguments; double quotes group, as in `ssh_config(5)`.
    static func tokenize(_ text: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var inQuotes = false
        var hasToken = false
        for character in text {
            if character == "\"" {
                inQuotes.toggle()
                hasToken = true
            } else if !inQuotes, character == " " || character == "\t" {
                if hasToken { tokens.append(current) }
                current = ""
                hasToken = false
            } else {
                current.append(character)
                hasToken = true
            }
        }
        if hasToken { tokens.append(current) }
        return tokens
    }

    // MARK: - Matching

    static func applies(_ block: Block, to alias: String) -> Bool {
        guard let patterns = block.patterns else { return !block.isMatchBlock }
        let host = alias.lowercased()
        var matched = false
        for pattern in patterns {
            let lowered = pattern.lowercased()
            if lowered.hasPrefix("!") {
                if wildcardMatch(host, String(lowered.dropFirst())) { return false }
            } else if wildcardMatch(host, lowered) {
                matched = true
            }
        }
        return matched
    }

    /// Glob match with `*` (any run, including empty) and `?` (exactly one character).
    static func wildcardMatch(_ text: String, _ pattern: String) -> Bool {
        let text = Array(text)
        let pattern = Array(pattern)
        var textIndex = 0
        var patternIndex = 0
        var starIndex: Int?
        var resumeIndex = 0
        while textIndex < text.count {
            if patternIndex < pattern.count, pattern[patternIndex] == "?" || pattern[patternIndex] == text[textIndex] {
                textIndex += 1
                patternIndex += 1
            } else if patternIndex < pattern.count, pattern[patternIndex] == "*" {
                starIndex = patternIndex
                resumeIndex = textIndex
                patternIndex += 1
            } else if let star = starIndex {
                patternIndex = star + 1
                resumeIndex += 1
                textIndex = resumeIndex
            } else {
                return false
            }
        }
        while patternIndex < pattern.count, pattern[patternIndex] == "*" { patternIndex += 1 }
        return patternIndex == pattern.count
    }

    // MARK: - Expansion

    /// Replaces `%x` tokens; unknown tokens stay as written, `%%` becomes `%`.
    static func expand(_ value: String, tokens: [String: String]) -> String {
        var result = ""
        var iterator = value.makeIterator()
        while let character = iterator.next() {
            guard character == "%" else {
                result.append(character)
                continue
            }
            guard let token = iterator.next() else {
                result.append("%")
                break
            }
            if token == "%" {
                result.append("%")
            } else if let replacement = tokens[String(token)] {
                result += replacement
            } else {
                result += "%\(token)"
            }
        }
        return result
    }

    static func expandPath(_ path: String, tokens: [String: String], homeDirectory: String?) -> String {
        var path = path
        if let homeDirectory, path == "~" || path.hasPrefix("~/") {
            path = homeDirectory + path.dropFirst()
        }
        return expand(path, tokens: tokens)
    }
}

/// The effective `~/.ssh/config` settings for one host alias.
public struct SSHConfigHost: Sendable, Hashable {
    /// What the user typed (the `Host` alias).
    public var alias: String
    /// The real host name (`HostName`), or the alias when none is set.
    public var hostName: String
    public var user: String?
    public var port: Int?
    /// Key files in the order `ssh` would try them, with `~` and `%` tokens expanded.
    public var identityFiles: [String]
    /// Set when the host needs a jump host or proxy command, which the sandboxed client can't use. The UI says so.
    public var proxyJump: String?
    public var proxyCommand: String?

    public init(
        alias: String, hostName: String, user: String? = nil, port: Int? = nil, identityFiles: [String] = [],
        proxyJump: String? = nil, proxyCommand: String? = nil
    ) {
        self.alias = alias
        self.hostName = hostName
        self.user = user
        self.port = port
        self.identityFiles = identityFiles
        self.proxyJump = proxyJump
        self.proxyCommand = proxyCommand
    }

    /// Whether connecting needs ProxyJump/ProxyCommand, which the built-in client doesn't support.
    public var requiresProxy: Bool { proxyJump != nil || proxyCommand != nil }
}
