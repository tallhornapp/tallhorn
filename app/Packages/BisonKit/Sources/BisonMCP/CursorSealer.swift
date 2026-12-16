import BSONCore
import BisonDomain
import BisonDriver
import CryptoKit
import Foundation

/// What a `next_cursor` continues: the query, where it stopped and who may continue it.
struct CursorState: Sendable, Hashable, Codable {
    enum Kind: String, Sendable, Hashable, Codable {
        case find, aggregate
    }

    var kind: Kind
    var connection: String
    var database: String
    var collection: String
    /// Canonical Extended JSON, so every BSON type survives exactly.
    var filter: String?
    var projection: String?
    var sort: String?
    /// Canonical Extended JSON of `{"p": [stages]}`.
    var pipeline: String?
    var offset: Int
    var limit: Int
    /// Hash of the principal the cursor was issued to.
    var principal: String
    /// Expiry, milliseconds since the Unix epoch.
    var expires: Int64

    var namespace: MongoNamespace { MongoNamespace(database: database, collection: collection) }

    init(
        find query: FindQuery, namespace: MongoNamespace, connection: String, offset: Int, limit: Int,
        principal: String, expires: Int64
    ) {
        self.kind = .find
        self.connection = connection
        self.database = namespace.database
        self.collection = namespace.collection
        self.filter = EJSONText.string(query.filter, canonical: true)
        self.projection = query.projection.map { EJSONText.string($0, canonical: true) }
        self.sort = query.sort.map { EJSONText.string($0, canonical: true) }
        self.offset = offset
        self.limit = limit
        self.principal = principal
        self.expires = expires
    }

    init(
        aggregate pipeline: [BSONDocument], namespace: MongoNamespace, connection: String, offset: Int, limit: Int,
        principal: String, expires: Int64
    ) {
        self.kind = .aggregate
        self.connection = connection
        self.database = namespace.database
        self.collection = namespace.collection
        let wrapper: BSONDocument = ["p": .array(BSONDocument(array: pipeline.map { .document($0) }))]
        self.pipeline = EJSONText.string(wrapper, canonical: true)
        self.offset = offset
        self.limit = limit
        self.principal = principal
        self.expires = expires
    }

    func findQuery() throws -> FindQuery {
        FindQuery(
            filter: try filter.map(EJSONText.document(from:)) ?? [:],
            projection: try projection.map(EJSONText.document(from:)),
            sort: try sort.map(EJSONText.document(from:)), skip: offset, limit: limit)
    }

    func stages() throws -> [BSONDocument] {
        guard let pipeline, case .array(let stages)? = try EJSONText.document(from: pipeline)["p"] else { return [] }
        return stages.values.compactMap { if case .document(let stage) = $0 { stage } else { nil } }
    }
}

/// Seals `next_cursor` handles: HMAC-SHA256 with a per-launch key over the whole state, bound to
/// the principal and valid for ten minutes. A forged or edited handle, one from another client,
/// or one from a previous launch never verifies, so it can't reach a different connection or query.
public final class CursorSealer: Sendable {
    public static let lifetime: TimeInterval = 600

    enum Verdict: Sendable, Hashable {
        case valid(CursorState)
        /// Authentic but past its lifetime.
        case expired(CursorState)
        /// Not issued by this launch to this principal.
        case forged
    }

    private let key: SymmetricKey
    private let now: @Sendable () -> Date

    public init(key: SymmetricKey = SymmetricKey(size: .bits256), now: @escaping @Sendable () -> Date = { Date() }) {
        self.key = key
        self.now = now
    }

    func expiry() -> Int64 {
        Int64((now().timeIntervalSince1970 + Self.lifetime) * 1000)
    }

    static func principalHash(_ key: String) -> String {
        SHA256.hash(data: Data(key.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    func seal(_ state: CursorState) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let payload = (try? encoder.encode(state)) ?? Data()
        let mac = HMAC<SHA256>.authenticationCode(for: payload, using: key)
        return Self.base64URL(payload) + "." + Self.base64URL(Data(mac))
    }

    func open(_ token: String, principalKey: String) -> Verdict {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, let payload = Self.data(base64URL: String(parts[0])),
            let mac = Self.data(base64URL: String(parts[1])),
            HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: payload, using: key),
            let state = try? JSONDecoder().decode(CursorState.self, from: payload),
            state.principal == Self.principalHash(principalKey)
        else { return .forged }
        return Int64(now().timeIntervalSince1970 * 1000) < state.expires ? .valid(state) : .expired(state)
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func data(base64URL text: String) -> Data? {
        var base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        return Data(base64Encoded: base64)
    }
}
