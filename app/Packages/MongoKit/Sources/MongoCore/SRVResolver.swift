import Foundation
import SuiteCore
import dnssd

/// One SRV answer.
public struct SRVRecord: Sendable, Hashable {
    public var priority: UInt16
    public var weight: UInt16
    public var port: UInt16
    public var target: String

    public init(priority: UInt16 = 0, weight: UInt16 = 0, port: UInt16, target: String) {
        self.priority = priority
        self.weight = weight
        self.port = port
        self.target = target
    }
}

/// DNS lookups needed for `mongodb+srv://`. The live implementation uses the system resolver (dnssd),
/// which honours VPN, split-DNS and encrypted-DNS configuration — unlike libresolv/`/etc/resolv.conf`.
public protocol DNSResolver: Sendable {
    func srvRecords(for name: String) async throws -> [SRVRecord]
    /// Each TXT record's strings, joined per the seedlist spec.
    func txtRecords(for name: String) async throws -> [String]
}

/// Resolves `mongodb+srv://` URIs to plain `mongodb://` seed lists (Initial DNS Seedlist Discovery spec).
public enum SeedListResolver {
    public enum Failure: Error, Sendable, Equatable, CustomStringConvertible {
        case notSRV
        case invalidSRVHost(String)
        case noRecords(String)
        case hostOutsideDomain(record: String, domain: String)
        case multipleTXTRecords
        case disallowedTXTOption(String)
        case invalidURI(String)

        public var description: String {
            switch self {
            case .notSRV:
                String(localized: "srvResolver.notSRV", defaultValue: "Not a mongodb+srv:// connection string.")
            case .invalidSRVHost(let host):
                String(
                    localized: "srvResolver.invalidHost",
                    defaultValue: "“\(host)” can't be used with mongodb+srv:// (one host name, no port).")
            case .noRecords(let name):
                String(localized: "srvResolver.noRecords", defaultValue: "No SRV records were found for \(name).")
            case .hostOutsideDomain(let record, let domain):
                String(
                    localized: "srvResolver.hostOutsideDomain",
                    defaultValue: "The DNS record “\(record)” isn't inside “\(domain)”, so it was rejected for safety.")
            case .multipleTXTRecords:
                String(
                    localized: "srvResolver.multipleTXTRecords",
                    defaultValue: "More than one DNS TXT record was found; the connection string is ambiguous.")
            case .disallowedTXTOption(let option):
                String(
                    localized: "srvResolver.disallowedTXTOption",
                    defaultValue: "The DNS TXT record sets “\(option)”, which only the connection string may set.")
            case .invalidURI(let reason): reason
            }
        }
    }

    static let allowedTXTOptions: Set<String> = ["authsource", "replicaset", "loadbalanced"]

    /// Resolves `uri` if it's `mongodb+srv://`, returning an equivalent `mongodb://` URI. Other URIs pass through.
    public static func resolve(
        _ uri: String, using resolver: any DNSResolver,
        random: @Sendable (Int) -> Int = { Int.random(in: 0..<$0) }
    ) async throws -> String {
        guard uri.hasPrefix("mongodb+srv://") else { return uri }
        let parts = try split(uri)
        guard !parts.host.contains(","), !parts.host.contains(":"), !parts.host.isEmpty else {
            throw Failure.invalidSRVHost(parts.host)
        }

        var options = parts.options
        let serviceName = options.first { $0.key.lowercased() == "srvservicename" }?.value ?? "mongodb"
        let records = try await resolver.srvRecords(for: "_\(serviceName)._tcp.\(parts.host)")
        guard !records.isEmpty else { throw Failure.noRecords(parts.host) }
        for record in records { try validate(record.target, against: parts.host) }

        // TXT: at most one record, only authSource/replicaSet/loadBalanced; URI options win.
        let txt = try await resolver.txtRecords(for: parts.host)
        guard txt.count <= 1 else { throw Failure.multipleTXTRecords }
        if let record = txt.first {
            for pair in record.split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1).map(String.init)
                guard kv.count == 2, allowedTXTOptions.contains(kv[0].lowercased()), isSafeTXTValue(kv[1]) else {
                    throw Failure.disallowedTXTOption(kv.first ?? String(pair))
                }
                if !options.contains(where: { $0.key.lowercased() == kv[0].lowercased() }) {
                    options.append((kv[0], kv[1]))
                }
            }
        }
        if !options.contains(where: { ["tls", "ssl"].contains($0.key.lowercased()) }) {
            options.insert(("tls", "true"), at: 0)
        }
        options.removeAll { ["srvservicename", "srvmaxhosts"].contains($0.key.lowercased()) }

        var hosts = records.sorted { ($0.priority, $0.target) < ($1.priority, $1.target) }
            .map { "\($0.target.trimmingSuffix(".")):\($0.port)" }  // DNS names may end with "."
        if let maxHosts = parts.options.first(where: { $0.key.lowercased() == "srvmaxhosts" }).flatMap({ Int($0.value) }
        ),
            maxHosts > 0, hosts.count > maxHosts
        {
            var chosen: [String] = []
            var pool = hosts
            while chosen.count < maxHosts { chosen.append(pool.remove(at: random(pool.count))) }
            hosts = chosen
        }

        let query = options.map { "\($0.key)=\($0.value)" }.joined(separator: "&")
        return "mongodb://" + parts.userInfo + hosts.joined(separator: ",") + "/" + parts.path
            + (query.isEmpty ? "" : "?" + query)
    }

    /// The spec's domain check: returned hosts must share the SRV host's parent domain. For SRV hosts with
    /// fewer than three labels, returned hosts must be strictly *below* the SRV host itself.
    static func validate(_ target: String, against srvHost: String) throws(Failure) {
        let host = srvHost.lowercased().trimmingSuffix(".")
        let record = target.lowercased().trimmingSuffix(".")
        // DNS labels may hold any bytes, and the target is spliced into a connection string: anything but a plain
        // host name (",", ":", "/", "?", NUL…) could add hosts or options, so it must be letters, digits, "-", "_".
        guard isHostName(record) else { throw .hostOutsideDomain(record: target, domain: host) }
        let labels = host.split(separator: ".")
        let domain = labels.count >= 3 ? labels.dropFirst().joined(separator: ".") : host
        guard record.hasSuffix("." + domain), record != host || labels.count >= 3 else {
            throw .hostOutsideDomain(record: target, domain: domain)
        }
    }

    static func isHostName(_ name: String) -> Bool {
        guard !name.isEmpty, name.utf8.count <= 253 else { return false }
        return name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            (1...63).contains(label.utf8.count)
                && label.unicodeScalars.allSatisfy {
                    $0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains($0) || $0 == "-" || $0 == "_")
                }
        }
    }

    /// TXT values end up in the connection string too: only characters that can't start another option or
    /// truncate the string (no "&", "=", "?", "/", "%", ",", "@", spaces or control characters).
    static func isSafeTXTValue(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 255
            && value.unicodeScalars.allSatisfy {
                $0.isASCII
                    && ($0.properties.isAlphabetic || ("0"..."9").contains($0) || "-_.".unicodeScalars.contains($0))
            }
    }

    struct Parts {
        var userInfo: String  // includes the trailing "@" when present
        var host: String
        var path: String
        var options: [(key: String, value: String)]
    }

    static func split(_ uri: String) throws(Failure) -> Parts {
        guard let schemeEnd = uri.range(of: "://") else { throw .notSRV }
        var rest = uri[schemeEnd.upperBound...]
        var query = ""
        if let q = rest.firstIndex(of: "?") {
            query = String(rest[rest.index(after: q)...])
            rest = rest[..<q]
        }
        var path = ""
        if let slash = rest.firstIndex(of: "/") {
            path = String(rest[rest.index(after: slash)...])
            rest = rest[..<slash]
        }
        var userInfo = ""
        if let at = rest.lastIndex(of: "@") {
            userInfo = String(rest[...at])
            rest = rest[rest.index(after: at)...]
        }
        let options = query.split(separator: "&").compactMap { pair -> (String, String)? in
            let kv = pair.split(separator: "=", maxSplits: 1).map(String.init)
            return kv.count == 2 ? (kv[0], kv[1]) : nil
        }
        return Parts(userInfo: userInfo, host: String(rest), path: path, options: options)
    }
}

extension String {
    fileprivate func trimmingSuffix(_ suffix: String) -> String {
        hasSuffix(suffix) ? String(dropLast(suffix.count)) : self
    }
}

// MARK: - System resolver (dnssd)

/// DNS via the system resolver (`DNSServiceQueryRecord`), honouring VPN/split-DNS configuration.
public struct SystemDNSResolver: DNSResolver {
    public var timeout: Duration

    public init(timeout: Duration = .seconds(10)) { self.timeout = timeout }

    public func srvRecords(for name: String) async throws -> [SRVRecord] {
        try await query(name, type: UInt16(kDNSServiceType_SRV)).compactMap(Self.parseSRV)
    }

    public func txtRecords(for name: String) async throws -> [String] {
        try await query(name, type: UInt16(kDNSServiceType_TXT)).map(Self.parseTXT)
    }

    /// Raw RDATA of every answer. NXDOMAIN / no such record yields an empty array.
    func query(_ name: String, type: UInt16) async throws -> [[UInt8]] {
        let collector = QueryCollector()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                collector.start(name: name, type: type, timeout: timeout, continuation: continuation)
            }
        } onCancel: {
            collector.finish(.failure(CancellationError()))
        }
    }

    /// SRV RDATA: priority(2) weight(2) port(2) target(DNS name).
    static func parseSRV(_ rdata: [UInt8]) -> SRVRecord? {
        guard rdata.count >= 7, let target = parseName(rdata, from: 6) else { return nil }
        func u16(_ i: Int) -> UInt16 { UInt16(rdata[i]) << 8 | UInt16(rdata[i + 1]) }
        return SRVRecord(priority: u16(0), weight: u16(2), port: u16(4), target: target)
    }

    /// TXT RDATA: length-prefixed character strings, concatenated (per the seedlist spec).
    static func parseTXT(_ rdata: [UInt8]) -> String {
        var index = 0
        var result = ""
        while index < rdata.count {
            let length = Int(rdata[index])
            let end = min(index + 1 + length, rdata.count)
            result += String(decoding: rdata[(index + 1)..<end], as: UTF8.self)
            index = end
        }
        return result
    }

    /// An uncompressed DNS wire-format name (dnssd returns names uncompressed in RDATA).
    static func parseName(_ bytes: [UInt8], from start: Int) -> String? {
        var labels: [String] = []
        var index = start
        while index < bytes.count {
            let length = Int(bytes[index])
            if length == 0 { return labels.joined(separator: ".") }
            guard length < 64, index + 1 + length <= bytes.count else { return nil }
            labels.append(String(decoding: bytes[(index + 1)..<(index + 1 + length)], as: UTF8.self))
            index += 1 + length
        }
        return nil
    }
}

/// How a query treats each dnssd answer. `kDNSServiceFlagsReturnIntermediates` is needed to hear "no such record"
/// at all from unicast DNS, but it also delivers answers that aren't the end of the lookup: a CNAME on the way to the
/// record asked for, or one resolver's negative answer while another (a VPN's, under split DNS) still answers. Ending
/// the query on those would report "no records" for a name that has them.
struct DNSAnswers {
    enum Next: Equatable {
        /// More answers follow.
        case wait
        /// The lookup is done; `records` is the answer.
        case finish
        /// Only negative answers so far: done, with no records, unless one arrives within the grace period.
        case finishUnlessAnswered
        case fail(DNSServiceErrorType)
    }

    let type: UInt16
    private(set) var records: [[UInt8]] = []

    init(type: UInt16) { self.type = type }

    mutating func receive(flags: DNSServiceFlags, error: DNSServiceErrorType, type answerType: UInt16, rdata: [UInt8]?)
        -> Next
    {
        let moreComing = flags & DNSServiceFlags(kDNSServiceFlagsMoreComing) != 0
        switch Int(error) {
        case kDNSServiceErr_NoError:
            if let rdata, answerType == type, flags & DNSServiceFlags(kDNSServiceFlagsAdd) != 0 {
                records.append(rdata)
            }
            // An answer of another type (a CNAME on the way) isn't the end: the record asked for follows it.
            return moreComing || records.isEmpty ? .wait : .finish
        case kDNSServiceErr_NoSuchRecord, kDNSServiceErr_NoSuchName:
            if moreComing { return .wait }
            return records.isEmpty ? .finishUnlessAnswered : .finish
        default:
            return .fail(error)
        }
    }
}

/// Owns one dnssd query; resumes its continuation exactly once (results, error, timeout or cancel).
private final class QueryCollector: @unchecked Sendable {
    // All mutable state is confined to `queue` (dnssd callbacks are delivered there too).
    private let queue = DispatchQueue(label: "app.tallhorn.dns")
    private var ref: DNSServiceRef?
    private var answers = DNSAnswers(type: 0)
    private var continuation: CheckedContinuation<[[UInt8]], any Error>?
    /// How long a negative answer waits for another resolver's positive one.
    private let negativeGrace: Duration

    init(negativeGrace: Duration = .milliseconds(300)) { self.negativeGrace = negativeGrace }

    func start(
        name: String, type: UInt16, timeout: Duration, continuation: CheckedContinuation<[[UInt8]], any Error>
    ) {
        queue.async { [self] in
            self.continuation = continuation
            self.answers = DNSAnswers(type: type)
            let context = Unmanaged.passUnretained(self).toOpaque()
            var ref: DNSServiceRef?
            let status = DNSServiceQueryRecord(
                &ref, DNSServiceFlags(kDNSServiceFlagsReturnIntermediates | kDNSServiceFlagsTimeout), 0, name, type,
                UInt16(kDNSServiceClass_IN), queryCallback, context)
            guard status == kDNSServiceErr_NoError, let ref else {
                return complete(.failure(DNSError(code: status)))
            }
            self.ref = ref
            DNSServiceSetDispatchQueue(ref, queue)
            queue.asyncAfter(deadline: .now() + Self.seconds(timeout)) { [weak self] in
                self?.complete(.failure(DNSError(code: DNSServiceErrorType(kDNSServiceErr_Timeout))))
            }
        }
    }

    func finish(_ result: Result<[[UInt8]], any Error>) {
        queue.async { [self] in complete(result) }
    }

    fileprivate func received(flags: DNSServiceFlags, error: DNSServiceErrorType, type: UInt16, rdata: [UInt8]?) {
        switch answers.receive(flags: flags, error: error, type: type, rdata: rdata) {
        case .wait:
            break
        case .finish:
            complete(.success(answers.records))
        case .finishUnlessAnswered:
            queue.asyncAfter(deadline: .now() + Self.seconds(negativeGrace)) { [weak self] in
                guard let self else { return }
                complete(.success(answers.records))
            }
        case .fail(let code):
            complete(.failure(DNSError(code: code)))
        }
    }

    private static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    private func complete(_ result: Result<[[UInt8]], any Error>) {
        guard let continuation else { return }
        self.continuation = nil
        if let ref { DNSServiceRefDeallocate(ref) }
        ref = nil
        continuation.resume(with: result)
    }
}

private func queryCallback(
    _ ref: DNSServiceRef?, _ flags: DNSServiceFlags, _ interface: UInt32, _ error: DNSServiceErrorType,
    _ name: UnsafePointer<CChar>?, _ type: UInt16, _ rrclass: UInt16, _ length: UInt16,
    _ rdata: UnsafeRawPointer?, _ ttl: UInt32, _ context: UnsafeMutableRawPointer?
) {
    guard let context else { return }
    let collector = Unmanaged<QueryCollector>.fromOpaque(context).takeUnretainedValue()
    let bytes = rdata.map { Array(UnsafeRawBufferPointer(start: $0, count: Int(length))) }
    collector.received(flags: flags, error: error, type: type, rdata: bytes)
}

/// A dnssd failure.
public struct DNSError: Error, Sendable, Hashable, CustomStringConvertible {
    public let code: DNSServiceErrorType
    public var description: String {
        code == DNSServiceErrorType(kDNSServiceErr_Timeout) ? "DNS lookup timed out" : "DNS lookup failed (\(code))"
    }
}
