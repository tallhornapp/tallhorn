import BSONCore
import CMongo
import os

// Conversions between BSONCore's byte-backed documents and libbson's `bson_t`. Pointers never escape the closure
// that received them: see the S1 use-after-free note in docs/spikes/S1-cmongo.md.

extension BSONDocument {
    /// Lends the document to C as a read-only `bson_t` (one copy into a libbson-owned buffer).
    func withBSON<R>(_ body: (UnsafePointer<bson_t>) throws -> R) rethrows -> R {
        let bytes = self.bytes
        let pointer = bytes.withUnsafeBufferPointer { bson_new_from_data($0.baseAddress, $0.count) }
        // `bson_new_from_data` only fails on malformed length prefixes, which BSONDocument rules out.
        guard let pointer else { preconditionFailure("libbson rejected a validated document") }
        defer { bson_destroy(pointer) }
        return try body(UnsafePointer(pointer))
    }

    /// Copies a libbson document. Call immediately: cursor documents are only valid until the next call.
    init(copying pointer: UnsafePointer<bson_t>) throws(BSONError) {
        let length = Int(pointer.pointee.len)
        guard let data = bson_get_data(pointer) else { throw BSONError.invalidLength(offset: 0) }
        try self.init(bytes: Array(UnsafeBufferPointer(start: data, count: length)))
    }
}

/// Caller-owned storage for libmongoc "reply" out-parameters. libmongoc always `bson_init`s a reply, so it must
/// not come from `bson_new()` (that leaks the heap struct). `bson_t` is declared 128-byte aligned.
final class ReplyStorage {
    let pointer: UnsafeMutablePointer<bson_t>
    /// Set once libmongoc owns the contents: they're then never destroyed here a second time.
    private var isHandedOff = false

    init() {
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: MemoryLayout<bson_t>.size, alignment: max(128, MemoryLayout<bson_t>.alignment))
        pointer = raw.bindMemory(to: bson_t.self, capacity: 1)
        bson_init(pointer)
    }

    deinit {
        if !isHandedOff { bson_destroy(pointer) }
        UnsafeMutableRawPointer(pointer).deallocate()
    }

    /// The reply for a call that takes its contents over and destroys it, such as
    /// `mongoc_cursor_new_from_command_reply_with_opts`. Only this storage is freed afterwards.
    func handOff() -> UnsafeMutablePointer<bson_t> {
        isHandedOff = true
        return pointer
    }

    /// The reply as a document; nil when libmongoc left it empty or invalid.
    var document: BSONDocument? {
        guard pointer.pointee.len > 5 else { return nil }
        return try? BSONDocument(copying: UnsafePointer(pointer))
    }
}

/// Process-wide libmongoc setup: `mongoc_init` once, with driver logs routed to the unified log.
enum MongoRuntime {
    static let logger = Logger(subsystem: "app.tallhorn.mongo", category: "driver")

    /// Touch before any other libmongoc call. Thread-safe (static initialisation runs once).
    static let initialize: Void = {
        mongoc_log_set_handler(
            { level, domain, message, _ in
                let domain = domain.map { String(cString: $0) } ?? "?"
                let message = message.map { String(cString: $0) } ?? ""
                switch level {
                case MONGOC_LOG_LEVEL_ERROR, MONGOC_LOG_LEVEL_CRITICAL:
                    MongoRuntime.logger.error("[\(domain, privacy: .public)] \(message, privacy: .private)")
                case MONGOC_LOG_LEVEL_WARNING:
                    MongoRuntime.logger.warning("[\(domain, privacy: .public)] \(message, privacy: .private)")
                default:
                    MongoRuntime.logger.debug("[\(domain, privacy: .public)] \(message, privacy: .private)")
                }
            }, nil)
        mongoc_init()
    }()

    static var driverVersion: String {
        _ = initialize
        return String(cString: mongoc_get_version())
    }
}
