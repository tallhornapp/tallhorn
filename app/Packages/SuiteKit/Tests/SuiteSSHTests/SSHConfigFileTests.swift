import SuiteTestSupport
import Testing

@testable import SuiteSSH

private let sample = """
    # Global defaults come first and apply everywhere
    ServerAliveInterval 30

    Host bastion prod-*
        HostName bastion.example.com
        User deploy
        Port 2222
        IdentityFile ~/.ssh/id_ed25519

    Host prod-db !prod-db-legacy
        HostName %h.internal
        IdentityFile ~/.ssh/%r@%h
        ProxyJump bastion

    Host *.corp  "quoted host"
      User=alice
      Port = 22
      IdentityFile "~/.ssh/key with space"

    Match host foo
        User matchuser

    Host *
        User fallback
        IdentityFile %d/.ssh/id_rsa
        ProxyCommand none
    """

@Test(
    "offers concrete Host aliases in file order, without wildcards or negations", .spec("CONN-16"),
    .timeLimit(.minutes(1)))
func configHostAliases() {
    let config = SSHConfigFile(parsing: sample)
    #expect(config.hostAliases == ["bastion", "prod-db", "quoted host"])
    #expect(SSHConfigFile(parsing: "Host a A b\nHost a").hostAliases == ["a", "b"])
}

@Test(
    "first obtained value wins and IdentityFile accumulates across matching blocks", .spec("CONN-16"),
    .timeLimit(.minutes(1)))
func configFirstValueWins() {
    let host = SSHConfigFile(parsing: sample).resolve("bastion", homeDirectory: "/Users/me")
    #expect(host.hostName == "bastion.example.com")
    #expect(host.user == "deploy")
    #expect(host.port == 2222)
    #expect(host.identityFiles == ["/Users/me/.ssh/id_ed25519", "/Users/me/.ssh/id_rsa"])
    #expect(!host.requiresProxy)
}

@Test("wildcards, negation and %-tokens resolve like ssh", .spec("CONN-16"), .timeLimit(.minutes(1)))
func configWildcardsAndTokens() {
    let config = SSHConfigFile(parsing: sample)
    let db = config.resolve("prod-db", homeDirectory: "/home/me")
    // `prod-*` in the first block matches too, so its HostName/User/Port win.
    #expect(db.hostName == "bastion.example.com")
    #expect(db.user == "deploy")
    #expect(db.identityFiles.first == "/home/me/.ssh/id_ed25519")
    #expect(db.identityFiles[1] == "/home/me/.ssh/deploy@bastion.example.com")
    #expect(db.proxyJump == "bastion")
    #expect(db.requiresProxy)

    let legacy = config.resolve("prod-db-legacy")
    #expect(legacy.proxyJump == nil)  // negated in the second block
    #expect(legacy.hostName == "bastion.example.com")

    let corp = config.resolve("git.CORP")
    #expect(corp.user == "alice")
    #expect(corp.port == 22)
    #expect(corp.hostName == "git.CORP")
    #expect(corp.identityFiles.first == "~/.ssh/key with space")  // no home directory given: left as written
}

@Test("Match blocks never apply and unknown hosts get only the catch-all", .spec("CONN-16"), .timeLimit(.minutes(1)))
func configMatchAndFallback() {
    let host = SSHConfigFile(parsing: sample).resolve("foo", homeDirectory: "/h", localUser: "me")
    #expect(host.user == "fallback")
    #expect(host.hostName == "foo")
    #expect(host.port == nil)
    #expect(host.identityFiles == ["/h/.ssh/id_rsa"])
    #expect(host.proxyCommand == nil)  // "none"
}

@Test("HostName %h expansion, ProxyCommand joins its arguments, invalid ports are skipped", .timeLimit(.minutes(1)))
func configEdgeCases() {
    let text = """
        Host jump
          HostName %h.example.com
          Port 70000
          Port 2200
          ProxyCommand ssh -W %h:%p gateway
          IdentityFile %u-%n-%p-%%-%x-%
          Compression
        """
    let host = SSHConfigFile(parsing: text).resolve("jump", localUser: "me")
    #expect(host.hostName == "jump.example.com")
    #expect(host.port == 2200)
    #expect(host.proxyCommand == "ssh -W %h:%p gateway")
    #expect(host.requiresProxy)
    #expect(host.identityFiles == ["me-jump-2200-%-%x-%"])
}

@Test("line parsing handles comments, '=' and quotes", .timeLimit(.minutes(1)))
func configLineParsing() {
    #expect(SSHConfigFile.parse(line: "   ") == nil)
    #expect(SSHConfigFile.parse(line: "  # comment") == nil)
    #expect(SSHConfigFile.parse(line: "Compression")?.keyword == "compression")
    #expect(SSHConfigFile.parse(line: "Compression")?.arguments == [])
    let equals = SSHConfigFile.parse(line: "User = bob")
    #expect(equals?.keyword == "user")
    #expect(equals?.arguments == ["bob"])
    #expect(SSHConfigFile.parse(line: "Port=22")?.arguments == ["22"])
    #expect(SSHConfigFile.tokenize("a  \"b c\" \"\" d") == ["a", "b c", "", "d"])
    #expect(SSHConfigFile.tokenize("\tx\t") == ["x"])
}

@Test(
    "glob matching", .timeLimit(.minutes(1)),
    arguments: [
        ("host", "host", true), ("host", "h*", true), ("host", "*", true), ("", "*", true), ("host", "h?st", true),
        ("host", "h?t", false), ("a.b.c", "*.c", true), ("a.b.c", "*.b", false), ("abcabd", "*abd", true),
        ("host", "hostx", false), ("hostx", "host", false), ("host", "**", true),
    ])
func configGlob(text: String, pattern: String, expected: Bool) {
    #expect(SSHConfigFile.wildcardMatch(text, pattern) == expected)
}

@Test("expandPath expands only a leading tilde", .timeLimit(.minutes(1)))
func configTilde() {
    #expect(SSHConfigFile.expandPath("~", tokens: [:], homeDirectory: "/h") == "/h")
    #expect(SSHConfigFile.expandPath("~/k", tokens: [:], homeDirectory: "/h") == "/h/k")
    #expect(SSHConfigFile.expandPath("~other/k", tokens: [:], homeDirectory: "/h") == "~other/k")
    #expect(SSHConfigFile.expandPath("/a/~/k", tokens: [:], homeDirectory: "/h") == "/a/~/k")
}

@Test(
    "lines the reader doesn't follow but ssh would are reported, once each, in file order", .spec("CONN-16"),
    .timeLimit(.minutes(1)))
func configUnsupportedDirectives() {
    #expect(SSHConfigFile(parsing: sample).unsupportedDirectives == ["Match"])
    let text = """
        Include ~/.ssh/config.d/*
        CanonicalizeHostname no
        AddressFamily any
        Host work
            HostName work.internal
            HostKeyAlias work-key
            CanonicalizeHostname yes
            AddressFamily inet
            BindAddress 10.0.0.2
        Match host *.corp exec "true"
            BindInterface en0
        Host other
            Include more.conf
            HostKeyAlias again
        """
    let config = SSHConfigFile(parsing: text)
    #expect(
        config.unsupportedDirectives == [
            "Include", "HostKeyAlias", "CanonicalizeHostname", "AddressFamily", "BindAddress", "Match",
            "BindInterface",
        ])
    // What it does follow still resolves as before.
    #expect(config.resolve("work").hostName == "work.internal")
    // Nothing to report: what ssh follows, settings that change nothing, and ProxyJump (refused when connecting).
    let plain = SSHConfigFile(parsing: "Host a\n  HostName b\n  User c\n  ProxyJump d\n  CanonicalizeHostname No\n")
    #expect(plain.unsupportedDirectives.isEmpty)
    #expect(SSHConfigFile(parsing: "").unsupportedDirectives.isEmpty)
}

@Test(
    "a server is a Host of the file only when a Host line names it, not through a wildcard", .spec("CONN-16"),
    .timeLimit(.minutes(1)))
func configHostEntries() {
    let config = SSHConfigFile(parsing: sample)
    #expect(config.hasHostEntry(for: "bastion"))
    #expect(config.hasHostEntry(for: "BASTION"))  // matched as ssh does, ignoring case
    #expect(config.hasHostEntry(for: "quoted host"))
    #expect(!config.hasHostEntry(for: "prod-web"))  // only `prod-*` names it
    #expect(!config.hasHostEntry(for: "git.corp"))  // only `*.corp`
    #expect(!config.hasHostEntry(for: "work"))  // only `Host *`
    #expect(!config.hasHostEntry(for: "prod-db-legacy"))  // only a negation names it
    #expect(!SSHConfigFile(parsing: "Host work !work").hasHostEntry(for: "work"))  // named, but excluded
    #expect(!SSHConfigFile(parsing: "HostName work").hasHostEntry(for: "work"))
}

@Test("the SSHConfigHost initializer keeps its arguments", .timeLimit(.minutes(1)))
func configHostInit() {
    let host = SSHConfigHost(alias: "a", hostName: "b")
    #expect(host.alias == "a")
    #expect(host.hostName == "b")
    #expect(host.identityFiles.isEmpty)
    #expect(!host.requiresProxy)
    #expect(SSHConfigHost(alias: "a", hostName: "b", proxyCommand: "nc").requiresProxy)
}
