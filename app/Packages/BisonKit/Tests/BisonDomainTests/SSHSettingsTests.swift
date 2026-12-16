import BisonDomain
import Foundation
import SuiteCore
import SuiteTestSupport
import Synchronization
import Testing

private let trusted = SSHHostKeyRecord(
    host: "bastion.example.com", port: 22, algorithm: "ssh-ed25519",
    fingerprint: "SHA256:uNiVztksCsDhcc0u9e8BujQXVUpKZIDTMczCvj3tD2s")

@Test(
    "SSH settings are saved without the forwarded port, and read back the same", .spec("CONN-16"),
    .timeLimit(.minutes(3)))
func sshSettingsRoundTrip() throws {
    var settings = SSHSettings(
        host: "bastion", port: 2222, username: "deploy", authentication: .privateKey, keyFilePath: "/k/id",
        configFilePath: "/k/config", trustedHostKey: trusted)
    settings.forwardedPort = 54321
    let data = try JSONEncoder().encode(settings)
    let text = String(decoding: data, as: UTF8.self)
    #expect(!text.contains("54321") && !text.contains("forwardedPort") && !text.contains("unreadable"))
    var decoded = try JSONDecoder().decode(SSHSettings.self, from: data)
    #expect(decoded.forwardedPort == nil)
    decoded.forwardedPort = 54321
    #expect(decoded == settings)
    #expect(settings.filePaths == ["/k/id", "/k/config"])
    #expect(SSHSettings(host: "h").filePaths.isEmpty)
}

@Test(
    "unreadable SSH settings come back empty, never as no SSH at all; an unreadable trusted key stays one",
    .spec("CONN-16"), .timeLimit(.minutes(3)))
func sshSettingsDecodeLeniently() throws {
    let odd = Data(#"{"host": 7, "port": "x", "authentication": "agent", "trustedHostKey": {"host": 1}}"#.utf8)
    let decoded = try JSONDecoder().decode(SSHSettings.self, from: odd)
    var expected = SSHSettings(host: "")
    expected.hasUnreadableTrustedHostKey = true
    #expect(decoded == expected)
    let partial = try JSONDecoder().decode(SSHSettings.self, from: Data(#"{"host": "b", "username": "u"}"#.utf8))
    #expect(partial == SSHSettings(host: "b", username: "u") && !partial.hasUnreadableTrustedHostKey)
    let none = try JSONDecoder().decode(SSHSettings.self, from: Data(#"{"host": "b", "trustedHostKey": null}"#.utf8))
    #expect(none.trustedHostKey == nil && !none.hasUnreadableTrustedHostKey)
}

@Test(
    "a trusted key that can't be read is saved as such until it's forgotten or another is trusted",
    .spec("CONN-16"), .timeLimit(.minutes(3)))
func unreadableTrustedKeyIsKept() throws {
    var settings = try JSONDecoder().decode(
        SSHSettings.self, from: Data(#"{"host": "b", "trustedHostKey": {"fingerprint": 3}}"#.utf8))
    #expect(settings.hasUnreadableTrustedHostKey && settings.trustedHostKey == nil)
    // Saved again (a moved key file, a renamed connection), it still can't be used.
    let saved = try JSONEncoder().encode(settings)
    #expect(try JSONDecoder().decode(SSHSettings.self, from: saved).hasUnreadableTrustedHostKey)
    settings.forgetHostKey()
    #expect(!settings.hasUnreadableTrustedHostKey && settings.trustedHostKey == nil)
    #expect(
        !(try JSONDecoder().decode(SSHSettings.self, from: try JSONEncoder().encode(settings)))
            .hasUnreadableTrustedHostKey)
    settings.hasUnreadableTrustedHostKey = true
    settings.trust(trusted)
    #expect(!settings.hasUnreadableTrustedHostKey && settings.trustedHostKey == trusted)
    // A readable key wins over a stale flag.
    let both = try JSONDecoder().decode(
        SSHSettings.self,
        from: Data(
            #"""
            {"host": "b", "unreadableTrustedHostKey": true, "trustedHostKey": {"host": "bastion.example.com",
            "port": 22, "algorithm": "ssh-ed25519", "fingerprint": "SHA256:uNiVztksCsDhcc0u9e8BujQXVUpKZIDTMczCvj3tD2s"}}
            """#.utf8))
    #expect(both.trustedHostKey == trusted && !both.hasUnreadableTrustedHostKey)
}

@Test(
    "a key trusted for another server or port is the one a question names as before", .spec("CONN-16"),
    .timeLimit(.minutes(3)))
func previousHostKey() {
    let settings = SSHSettings(host: "bastion.example.com", trustedHostKey: trusted)
    #expect(settings.previousHostKey(for: trusted) == nil)  // the same server: no question at all
    var otherPort = trusted
    otherPort.port = 2222
    #expect(settings.previousHostKey(for: otherPort) == trusted)
    let otherServer = SSHHostKeyRecord(host: "new.example.com", port: 22, algorithm: "ssh-ed25519", fingerprint: "f")
    #expect(settings.previousHostKey(for: otherServer) == trusted)
    #expect(SSHSettings(host: "b").previousHostKey(for: otherServer) == nil)
}

@Test(
    "the server shows its port only when it isn't 22, an IPv6 address in brackets", .spec("CONN-16"),
    .timeLimit(.minutes(3)))
func sshDisplayServer() {
    #expect(SSHSettings(host: "bastion").displayServer == "bastion")
    #expect(SSHSettings(host: "bastion", port: 22).displayServer == "bastion")
    #expect(SSHSettings(host: "bastion", port: 2222).displayServer == "bastion:2222")
    #expect(SSHSettings(host: "fe80::1", port: 2222).displayServer == "[fe80::1]:2222")
    let profile = ConnectionProfile(name: "x", uri: "mongodb://db.internal:27017", ssh: SSHSettings(host: "bastion"))
    #expect(profile.displayHostWithTunnel == "db.internal:27017 through bastion")
    #expect(ConnectionProfile(name: "x", uri: "mongodb://db").displayHostWithTunnel == "db")
    #expect(
        ConnectionProfile(name: "x", uri: "mongodb://db", ssh: SSHSettings(host: "")).displayHostWithTunnel == "db")
}

@Test(
    "a trusted key names its server and port; an IPv6 server always in brackets", .spec("CONN-16"),
    .timeLimit(.minutes(3)))
func hostKeyServerDisplay() {
    #expect(trusted.display == "bastion.example.com:22" && trusted.displayServer == "bastion.example.com")
    let ipv6 = SSHHostKeyRecord(host: "fe80::1", port: 22, algorithm: "ssh-ed25519", fingerprint: "f")
    #expect(ipv6.display == "[fe80::1]:22" && ipv6.displayServer == "[fe80::1]")
    var otherPort = ipv6
    otherPort.port = 2222
    #expect(otherPort.displayServer == "[fe80::1]:2222")
}

@Test("host keys show the type ssh-keygen names, and belong to one server", .spec("CONN-16"), .timeLimit(.minutes(3)))
func hostKeyRecords() {
    #expect(trusted.keyType == "ED25519")
    func type(_ algorithm: String) -> String {
        SSHHostKeyRecord(host: "h", port: 22, algorithm: algorithm, fingerprint: "f").keyType
    }
    #expect(type("ecdsa-sha2-nistp256") == "ECDSA" && type("ecdsa-sha2-nistp521") == "ECDSA")
    #expect(type("ssh-rsa") == "RSA" && type("ssh-dss") == "DSA" && type("ssh-ed448") == "ED448")
    #expect(type("sk-ssh-ed25519@openssh.com") == "sk-ssh-ed25519@openssh.com")
    #expect(trusted.isFor(host: "Bastion.Example.com", port: 22))
    #expect(!trusted.isFor(host: "bastion.example.com", port: 2222))
    #expect(!trusted.isFor(host: "other.example.com", port: 22))
}

@Test("printed or mirrored, a tunnel request never shows its secret", .spec("CONN-16"), .timeLimit(.minutes(3)))
func tunnelRequestHidesItsSecret() {
    let request = SSHTunnelRequest(
        settings: SSHSettings(host: "bastion", port: 2222), secret: "canary-hunter2",
        target: .init(host: "db.internal", port: 27017), trust: { _ in false })
    var dumped = ""
    dump(request, to: &dumped)
    for text in [String(describing: request), String(reflecting: request), "\(request)", dumped] {
        #expect(!text.contains("canary-hunter2"), "\(text)")
    }
    #expect(request.description == "SSHTunnelRequest(server: bastion:2222, secret: ••••, target: db.internal:27017)")
    let noSecret = SSHTunnelRequest(
        settings: SSHSettings(host: "b"), secret: nil, target: .init(host: "h", port: 1), trust: { _ in false })
    #expect(noSecret.debugDescription.contains("secret: none"))
    #expect(Mirror(reflecting: request).children.map(\.label) == ["settings", "target"])
}

@Test(
    "only the user, in Tallhorn's windows, may be asked about a new host key", .spec("CONN-16"), .timeLimit(.minutes(3))
)
func connectInitiators() async {
    #expect(ConnectInitiator.user.mayAskUser && ConnectInitiator.userInSheet(UUID()).mayAskUser)
    #expect(!ConnectInitiator.background.mayAskUser && !ConnectInitiator.agent.mayAskUser)
    #expect(!ConnectInitiator.link.mayAskUser)
    // Who's behind the current task: the user unless something says otherwise, and what it starts inherits it.
    #expect(ConnectInitiator.current == .user)
    let inherited = await ConnectInitiator.$current.withValue(.agent) {
        await Task { ConnectInitiator.current }.value
    }
    #expect(inherited == .agent && ConnectInitiator.current == .user)
}

@Test("the forwarding target is the first host, port 27017 by default", .spec("CONN-16"), .timeLimit(.minutes(3)))
func forwardingTarget() throws {
    #expect(try SSHForwarding.target(of: "mongodb://db.internal") == .init(host: "db.internal", port: 27017))
    #expect(try SSHForwarding.target(of: "mongodb://u@a:1,b:2/?replicaSet=rs") == .init(host: "a", port: 1))
    let ipv6 = try SSHForwarding.target(of: "mongodb://[::1]:27018")
    #expect(ipv6 == .init(host: "::1", port: 27018) && ipv6.display == "[::1]:27018")
    #expect(SSHForwarding.Target(host: "a", port: 1).display == "a:1")
    #expect(throws: Problem.self) { _ = try SSHForwarding.target(of: "http://nope") }
    #expect(throws: Problem.self) { _ = try SSHForwarding.target(of: MongoURI(hosts: [])) }
}

@Test(
    "DNS seed lists and socket files are refused before connecting, with a way out", .spec("CONN-16"),
    .timeLimit(.minutes(3)))
func forwardingRefusals() throws {
    let srv = try MongoURI(parsing: "mongodb+srv://cluster0.example.net")
    let refusal = try #require(SSHForwarding.refusal(for: srv))
    #expect(refusal.title.contains("mongodb+srv") && refusal.recoverySuggestion != nil)
    #expect(throws: refusal) { _ = try SSHForwarding.target(of: srv) }
    #expect(throws: refusal) { _ = try SSHForwarding.tunneledURI(srv.string, localPort: 1) }
    let socket = try MongoURI(parsing: "mongodb://%2Ftmp%2Fmongodb-27017.sock")
    #expect(SSHForwarding.refusal(for: socket)?.title == "A socket file can't go through an SSH tunnel")
    #expect(SSHForwarding.refusal(for: try MongoURI(parsing: "mongodb://h")) == nil)
}

@Test(
    "through a tunnel the URI names one local host, connected to directly", .spec("CONN-16"), .timeLimit(.minutes(3)))
func tunneledURIs() throws {
    #expect(
        try SSHForwarding.tunneledURI("mongodb://ann:pw@db.internal/app?authSource=admin", localPort: 54321)
            == "mongodb://ann:pw@127.0.0.1:54321/app?authSource=admin&directConnection=true")
    // A replica set: the first member only, without discovery (its members' names mean nothing here).
    #expect(
        try SSHForwarding.tunneledURI(
            "mongodb://a:1,b:2/?replicaSet=rs0&directConnection=false&tls=true", localPort: 7)
            == "mongodb://127.0.0.1:7/?directConnection=true&tls=true")
    // Behind a load balancer the driver already uses one host; directConnection would be refused with it.
    #expect(
        try SSHForwarding.tunneledURI("mongodb://lb/?loadBalanced=true", localPort: 7)
            == "mongodb://127.0.0.1:7/?loadBalanced=true")
    #expect(throws: Problem.self) { _ = try SSHForwarding.tunneledURI("not a uri", localPort: 7) }
}

@Test(
    "several hosts are explained before connecting; one host needs no note", .spec("CONN-16"), .timeLimit(.minutes(3)))
func forwardingNotes() throws {
    let note = try #require(SSHForwarding.note(for: try MongoURI(parsing: "mongodb://a:1,b:2/?replicaSet=rs0")))
    #expect(note.contains("a:1") && note.contains("first host"))
    #expect(SSHForwarding.note(for: try MongoURI(parsing: "mongodb://a:1")) == nil)
    #expect(SSHForwarding.note(for: try MongoURI(parsing: "mongodb+srv://c.example.net")) == nil)
}

@Test(
    "TLS through a tunnel is flagged when it would check the certificate against 127.0.0.1", .spec("CONN-16"),
    .timeLimit(.minutes(3)))
func tlsThroughTunnel() throws {
    #expect(!SSHForwarding.tlsChecksTunnelAddress(try MongoURI(parsing: "mongodb://h")))
    #expect(SSHForwarding.tlsChecksTunnelAddress(try MongoURI(parsing: "mongodb://h/?tls=true")))
    #expect(
        !SSHForwarding.tlsChecksTunnelAddress(
            try MongoURI(parsing: "mongodb://h/?tls=true&tlsAllowInvalidHostnames=true")))
    #expect(!SSHForwarding.tlsChecksTunnelAddress(try MongoURI(parsing: "mongodb://h/?tls=true&tlsInsecure=true")))
}

@Test(
    "SSH steps run first in Test Connection, and a failure skips everything after it", .spec("CONN-05", "CONN-16"),
    .timeLimit(.minutes(3)))
func sshTestSteps() {
    let kinds = ConnectionTestStep.Kind.allCases
    #expect(Array(kinds.prefix(4)) == [.sshServer, .sshHostKey, .sshSignIn, .sshTunnel])
    #expect(Set(kinds.map(\.title)).count == kinds.count)
    let skipped = ConnectionTestStep.notReached(after: .sshHostKey)
    #expect(skipped.map(\.kind) == [.sshSignIn, .sshTunnel, .resolve, .connect, .authenticate, .server])
    #expect(skipped.allSatisfy { $0.status == .skipped("Not reached") })
    #expect(ConnectionTestStep.notReached(after: .server).isEmpty)
}

@Test(
    "without the built-in client, an SSH connection fails with an explanation, at Test Connection's first step",
    .spec("CONN-16", "CONN-05"), .timeLimit(.minutes(3)))
func unavailableTunnels() async {
    let request = SSHTunnelRequest(
        settings: SSHSettings(host: "b"), secret: nil, target: .init(host: "h", port: 1), trust: { _ in true })
    let reported = Mutex<[ConnectionTestStep]>([])
    let error = await #expect(throws: Problem.self) {
        _ = try await UnavailableSSHTunnels().open(request, report: { step in reported.withLock { $0.append(step) } })
    }
    let steps = reported.withLock { $0 }
    #expect(steps.map(\.kind) == ConnectionTestStep.Kind.allCases)
    #expect(steps.first?.status == .failed(error ?? Problem(title: "", message: "")))
    #expect(steps.dropFirst().allSatisfy { $0.status == .skipped("Not reached") })
}
