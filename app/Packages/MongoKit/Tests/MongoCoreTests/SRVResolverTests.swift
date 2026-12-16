import Foundation
import SuiteTestSupport
import Testing
import dnssd

@testable import MongoCore

/// Scripted DNS answers keyed by query name.
struct FakeDNS: DNSResolver {
    var srv: [String: [SRVRecord]] = [:]
    var txt: [String: [String]] = [:]
    var failure: (any Error)?

    func srvRecords(for name: String) async throws -> [SRVRecord] {
        if let failure { throw failure }
        return srv[name] ?? []
    }

    func txtRecords(for name: String) async throws -> [String] { txt[name] ?? [] }
}

private let atlas = FakeDNS(
    srv: [
        "_mongodb._tcp.cluster0.abcde.mongodb.net": [
            SRVRecord(priority: 0, port: 27017, target: "shard-00-01.abcde.mongodb.net."),
            SRVRecord(priority: 0, port: 27017, target: "shard-00-00.abcde.mongodb.net"),
        ]
    ],
    txt: ["cluster0.abcde.mongodb.net": ["authSource=admin&replicaSet=atlas-xyz"]])

@Test("an Atlas SRV URI becomes a seed list with TXT options and TLS on", .spec("CONN-01"))
func atlasSeedList() async throws {
    let uri = try await SeedListResolver.resolve(
        "mongodb+srv://user:pw@cluster0.abcde.mongodb.net/app?retryWrites=true", using: atlas)
    #expect(
        uri
            == "mongodb://user:pw@shard-00-00.abcde.mongodb.net:27017,shard-00-01.abcde.mongodb.net:27017/app?tls=true&retryWrites=true&authSource=admin&replicaSet=atlas-xyz"
    )
}

@Test("URI options win over TXT options, and an explicit tls=false is kept")
func uriOptionsWin() async throws {
    let uri = try await SeedListResolver.resolve(
        "mongodb+srv://cluster0.abcde.mongodb.net/?authSource=other&tls=false", using: atlas)
    #expect(uri.hasSuffix("?authSource=other&tls=false&replicaSet=atlas-xyz"))
}

@Test("non-SRV URIs pass through untouched")
func passThrough() async throws {
    #expect(try await SeedListResolver.resolve("mongodb://h:1", using: FakeDNS()) == "mongodb://h:1")
}

@Test(
    "the spec's safety rules reject bad hosts and records",
    arguments: [
        (
            "mongodb+srv://a.b.example.com,c.example.com",
            SeedListResolver.Failure.invalidSRVHost("a.b.example.com,c.example.com")
        ),
        ("mongodb+srv://a.example.com:27017", .invalidSRVHost("a.example.com:27017")),
        ("mongodb+srv://empty.example.com", .noRecords("empty.example.com")),
        ("mongodb+srv://evil.example.com", .hostOutsideDomain(record: "attacker.com", domain: "example.com")),
        ("mongodb+srv://twotxt.example.com", .multipleTXTRecords),
        ("mongodb+srv://badtxt.example.com", .disallowedTXTOption("ssl")),
    ])
func safetyRules(uri: String, failure: SeedListResolver.Failure) async {
    let dns = FakeDNS(
        srv: [
            "_mongodb._tcp.evil.example.com": [SRVRecord(port: 1, target: "attacker.com")],
            "_mongodb._tcp.twotxt.example.com": [SRVRecord(port: 1, target: "h.example.com")],
            "_mongodb._tcp.badtxt.example.com": [SRVRecord(port: 1, target: "h.example.com")],
        ],
        txt: ["twotxt.example.com": ["a=1", "b=2"], "badtxt.example.com": ["ssl=false"]])
    await #expect(throws: failure) { _ = try await SeedListResolver.resolve(uri, using: dns) }
    #expect(!failure.description.isEmpty)
}

@Test("two-label SRV hosts require returned hosts strictly below them")
func shortDomains() throws {
    try SeedListResolver.validate("db.localhost.test", against: "localhost.test")
    #expect(throws: SeedListResolver.Failure.self) {
        try SeedListResolver.validate("localhost.test", against: "localhost.test")
    }
    #expect(throws: SeedListResolver.Failure.self) {
        try SeedListResolver.validate("x.other.test", against: "localhost.test")
    }
    try SeedListResolver.validate("shard.EXAMPLE.com.", against: "cluster.example.com")
}

@Test("custom service names and srvMaxHosts are honoured and stripped from the result")
func serviceNameAndMaxHosts() async throws {
    let dns = FakeDNS(srv: [
        "_custom._tcp.c.example.com": (1...5).map { SRVRecord(port: 27017, target: "h\($0).example.com") }
    ])
    let uri = try await SeedListResolver.resolve(
        "mongodb+srv://c.example.com/?srvServiceName=custom&srvMaxHosts=2", using: dns, random: { _ in 0 })
    #expect(uri == "mongodb://h1.example.com:27017,h2.example.com:27017/?tls=true")
}

@Test("resolver errors propagate")
func resolverErrors() async {
    struct Boom: Error {}
    await #expect(throws: Boom.self) {
        _ = try await SeedListResolver.resolve("mongodb+srv://c.example.com", using: FakeDNS(failure: Boom()))
    }
    #expect(throws: SeedListResolver.Failure.notSRV) { _ = try SeedListResolver.split("nonsense") }
    #expect(SeedListResolver.Failure.notSRV.description.contains("mongodb+srv"))
    #expect(SeedListResolver.Failure.invalidURI("x").description == "x")
}

@Test("SRV, TXT and name wire formats parse; malformed data is rejected")
func wireFormats() {
    let srv: [UInt8] = [0, 1, 0, 2, 0x69, 0x89, 3, 0x61, 0x62, 0x63, 3, 0x63, 0x6F, 0x6D, 0]
    #expect(SystemDNSResolver.parseSRV(srv) == SRVRecord(priority: 1, weight: 2, port: 27017, target: "abc.com"))
    #expect(SystemDNSResolver.parseSRV([0, 1]) == nil)
    #expect(SystemDNSResolver.parseName([3, 0x61], from: 0) == nil)
    #expect(SystemDNSResolver.parseName([2, 0x61, 0x62], from: 0) == nil)
    #expect(SystemDNSResolver.parseTXT([3, 0x61, 0x3D, 0x31, 3, 0x26, 0x62, 0x3D, 1, 0x32]) == "a=1&b=2")
    #expect(DNSError(code: -65568).description.contains("timed out"))
    #expect(DNSError(code: -1).description.contains("failed"))
}

@Test("the system resolver answers real SRV and TXT queries", .tags(.integration), .integrationOnly)
func systemResolver() async throws {
    let resolver = SystemDNSResolver()
    let records = try await resolver.srvRecords(for: "_imaps._tcp.gmail.com")
    #expect(records.contains { $0.target.hasSuffix("gmail.com") && $0.port == 993 })
    #expect(try await resolver.txtRecords(for: "gmail.com").contains { $0.contains("v=spf1") })
    #expect(try await resolver.srvRecords(for: "_mongodb._tcp.does-not-exist.invalid").isEmpty)
}

@Test(
    "DNS answers can't inject hosts or options into the connection string",
    arguments: [
        "evil.net:27017,a.example.com", "h/?tlsInsecure=true&x=y.example.com", "evil.net\u{0}.example.com",
        "a@b.example.com", "a b.example.com", "..example.com", "é.example.com",
    ])
func srvTargetInjection(target: String) async {
    let dns = FakeDNS(srv: ["_mongodb._tcp.c.example.com": [SRVRecord(port: 27017, target: target)]])
    await #expect(throws: SeedListResolver.Failure.self) {
        _ = try await SeedListResolver.resolve("mongodb+srv://c.example.com", using: dns)
    }
}

@Test(
    "TXT values can't add options or truncate the string",
    arguments: [
        "replicaSet=rs0\u{0}", "replicaSet=rs0&tls=false", "authSource=a%26tls%3Dfalse", "replicaSet=",
        "authSource=a?b",
    ])
func txtValueInjection(record: String) async {
    let dns = FakeDNS(
        srv: ["_mongodb._tcp.c.example.com": [SRVRecord(port: 27017, target: "h.example.com")]],
        txt: ["c.example.com": [record]])
    await #expect(throws: SeedListResolver.Failure.self) {
        _ = try await SeedListResolver.resolve("mongodb+srv://c.example.com", using: dns)
    }
}

@Test("the resolved URI always starts its options with tls=true unless the URI set TLS itself")
func tlsFirst() async throws {
    let uri = try await SeedListResolver.resolve("mongodb+srv://cluster0.abcde.mongodb.net", using: atlas)
    #expect(uri.contains("/?tls=true&authSource=admin&replicaSet=atlas-xyz"))
}

// MARK: - Answers from dnssd

private let srvType = UInt16(kDNSServiceType_SRV)
private let add = DNSServiceFlags(kDNSServiceFlagsAdd)
private let moreComing = DNSServiceFlags(kDNSServiceFlagsMoreComing)
private let noError = DNSServiceErrorType(kDNSServiceErr_NoError)
private let noSuchRecord = DNSServiceErrorType(kDNSServiceErr_NoSuchRecord)
private let record: [UInt8] = [0, 1, 0, 2, 0x69, 0x89, 3, 0x61, 0x62, 0x63, 3, 0x63, 0x6F, 0x6D, 0]

@Test("a CNAME on the way to the record doesn't end the lookup", .spec("CONN-01"))
func intermediateAnswersWait() {
    var answers = DNSAnswers(type: srvType)
    #expect(
        answers.receive(
            flags: add, error: noError, type: UInt16(kDNSServiceType_CNAME), rdata: [3, 0x61, 0x62, 0x63, 0]) == .wait)
    #expect(answers.records.isEmpty)
    #expect(answers.receive(flags: add, error: noError, type: srvType, rdata: record) == .finish)
    #expect(answers.records == [record])
}

@Test("one resolver's negative answer waits for another's records", .spec("CONN-01"))
func negativeAnswersWaitForOthers() {
    var answers = DNSAnswers(type: srvType)
    #expect(answers.receive(flags: 0, error: noSuchRecord, type: srvType, rdata: nil) == .finishUnlessAnswered)
    #expect(answers.receive(flags: add, error: noError, type: srvType, rdata: record) == .finish)
    #expect(answers.records == [record])
}

@Test("answers end the lookup when no more are coming", .spec("CONN-01"))
func answersEndTheLookup() {
    var answers = DNSAnswers(type: srvType)
    #expect(answers.receive(flags: add | moreComing, error: noError, type: srvType, rdata: record) == .wait)
    #expect(answers.receive(flags: moreComing, error: noSuchRecord, type: srvType, rdata: nil) == .wait)
    #expect(answers.receive(flags: add, error: noError, type: srvType, rdata: record) == .finish)
    #expect(answers.records.count == 2)
    // A negative answer after records keeps them.
    #expect(answers.receive(flags: 0, error: noSuchRecord, type: srvType, rdata: nil) == .finish)
    #expect(answers.records.count == 2)
    let failure = DNSServiceErrorType(kDNSServiceErr_Timeout)
    #expect(answers.receive(flags: 0, error: failure, type: srvType, rdata: nil) == .fail(failure))
}
