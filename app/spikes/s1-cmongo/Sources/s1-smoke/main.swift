// Spike S1 smoke test: libmongoc 2.x + libbson via CMongo.xcframework from Swift 6.
// Usage: MONGODB_URI=mongodb://... swift run -c release s1-smoke
// Exits non-zero on any failure or BSON round-trip mismatch.
import CMongo
import Foundation

// MARK: - Helpers

struct SmokeFailure: Error, CustomStringConvertible {
    let description: String
}

func fail(_ message: String) -> SmokeFailure { SmokeFailure(description: message) }

func stderr(_ s: String) {
    FileHandle.standardError.write(Data((s + "\n").utf8))
}

extension bson_error_t {
    var messageString: String {
        withUnsafeBytes(of: message) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
    }
    var summary: String { "domain=\(domain) code=\(code) \(messageString)" }
}

/// Canonical Extended JSON of a document (libbson's encoder; exact for every type).
func canonicalEJSON(_ doc: UnsafePointer<bson_t>) -> String {
    var len = 0
    guard let s = bson_as_canonical_extended_json(doc, &len) else { return "<invalid>" }
    defer { bson_free(s) }
    return String(cString: s)
}

func relaxedEJSON(_ doc: UnsafePointer<bson_t>) -> String {
    var len = 0
    guard let s = bson_as_relaxed_extended_json(doc, &len) else { return "<invalid>" }
    defer { bson_free(s) }
    return String(cString: s)
}

func decimalString(_ d: bson_decimal128_t) -> String {
    var d = d
    var buf = [CChar](repeating: 0, count: Int(BSON_DECIMAL128_STRING))
    bson_decimal128_to_string(&d, &buf)
    return buf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
}

func find(_ doc: UnsafePointer<bson_t>, _ key: String) throws -> bson_iter_t {
    var it = bson_iter_t()
    guard bson_iter_init_find(&it, doc, key) else { throw fail("key \(key) missing") }
    return it
}

func expect(_ cond: Bool, _ what: String) throws {
    if cond { print("  ok  \(what)") } else { throw fail("MISMATCH: \(what)") }
}

/// Caller-owned storage for a `bson_t` out-parameter ("reply"): libmongoc always
/// bson_init()s it, so it must NOT come from bson_new() (that would leak the heap struct).
/// bson_t is declared BSON_ALIGNED(128); allocate with that alignment explicitly.
final class Reply {
    let ptr: UnsafeMutablePointer<bson_t>
    init() {
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: MemoryLayout<bson_t>.size, alignment: max(128, MemoryLayout<bson_t>.alignment))
        ptr = raw.bindMemory(to: bson_t.self, capacity: 1)
        bson_init(ptr)  // valid empty doc (static flag: bson_destroy won't free the struct)
    }
    deinit {
        bson_destroy(ptr) // frees buffers; struct itself is ours (static flag)
        UnsafeMutableRawPointer(ptr).deallocate()
    }
    var ro: UnsafePointer<bson_t> { UnsafePointer(ptr) }
}

/// Owned bson_t* (heap-allocated by bson_new). `ro`/`ptr` are only valid while the Doc is alive: bind it to a
/// `let` in the enclosing scope (lexical lifetime) — never call `.ro` on a temporary.
final class Doc {
    let ptr: UnsafeMutablePointer<bson_t>
    init() { ptr = bson_new() }
    init(copying p: UnsafePointer<bson_t>) { ptr = bson_copy(p) }
    deinit { bson_destroy(ptr) }
    var ro: UnsafePointer<bson_t> { UnsafePointer(ptr) }

    @discardableResult func utf8(_ k: String, _ v: String) -> Doc {
        precondition(bson_append_utf8(ptr, k, -1, v, -1))
        return self
    }
    @discardableResult func int32(_ k: String, _ v: Int32) -> Doc {
        precondition(bson_append_int32(ptr, k, -1, v))
        return self
    }
    @discardableResult func int64(_ k: String, _ v: Int64) -> Doc {
        precondition(bson_append_int64(ptr, k, -1, v))
        return self
    }
    @discardableResult func double(_ k: String, _ v: Double) -> Doc {
        precondition(bson_append_double(ptr, k, -1, v))
        return self
    }
    @discardableResult func bool(_ k: String, _ v: Bool) -> Doc {
        precondition(bson_append_bool(ptr, k, -1, v))
        return self
    }
    @discardableResult func doc(_ k: String, _ v: Doc) -> Doc {
        precondition(bson_append_document(ptr, k, -1, v.ptr))
        return self
    }
    @discardableResult func array(_ k: String, _ v: Doc) -> Doc {
        precondition(bson_append_array(ptr, k, -1, v.ptr))
        return self
    }
}

// MARK: - Log handler (installed before mongoc_init so nothing goes to stdout)

mongoc_log_set_handler(
    { level, domain, message, _ in
        // MONGOC_LOG_LEVEL_ERROR = 0, CRITICAL = 1, WARNING = 2, then MESSAGE/INFO/DEBUG/TRACE.
        guard level.rawValue <= MONGOC_LOG_LEVEL_WARNING.rawValue else { return }
        let d = domain.map { String(cString: $0) } ?? "?"
        let m = message.map { String(cString: $0) } ?? ""
        FileHandle.standardError.write(Data("[mongoc \(level.rawValue) \(d)] \(m)\n".utf8))
    }, nil)

mongoc_init()

// MARK: - Main

func run() throws {
    print("libmongoc \(String(cString: mongoc_get_version())) · libbson \(String(cString: bson_get_version()))")

    guard let uriString = ProcessInfo.processInfo.environment["MONGODB_URI"], !uriString.isEmpty else {
        throw fail("MONGODB_URI is not set")
    }
    var error = bson_error_t()
    guard let uri = mongoc_uri_new_with_error(uriString, &error) else { throw fail("bad URI: \(error.summary)") }
    defer { mongoc_uri_destroy(uri) }
    mongoc_uri_set_option_as_int32(uri, MONGOC_URI_SERVERSELECTIONTIMEOUTMS, 5000)
    mongoc_uri_set_appname(uri, "bison-s1")

    guard let pool = mongoc_client_pool_new_with_error(uri, &error) else { throw fail("pool: \(error.summary)") }
    defer { mongoc_client_pool_destroy(pool) }
    // Must be configured before the first pop.
    guard mongoc_client_pool_set_error_api(pool, 2) else { throw fail("set_error_api(2) failed") }
    guard let client = mongoc_client_pool_pop(pool) else { throw fail("pool pop returned NULL") }
    defer { mongoc_client_pool_push(pool, client) }

    // 1. hello
    do {
        let cmd = Doc().int32("hello", 1)
        let reply = Reply()
        guard mongoc_client_command_simple(client, "admin", cmd.ro, nil, reply.ptr, &error) else {
            throw fail("hello failed: \(error.summary)")
        }
        var it = try find(reply.ro, "maxWireVersion")
        let wire = bson_iter_int32(&it)
        it = try find(reply.ro, "setName")
        let setName = String(cString: bson_iter_utf8(&it, nil))
        print("hello: maxWireVersion=\(wire) setName=\(setName)")
        try expect(wire >= 25, "maxWireVersion >= 25 (MongoDB 8.0)")
    }

    // 2. Round-trip every tricky type
    let dbName = "bison_s1_\(getpid())"
    guard let db = mongoc_client_get_database(client, dbName) else { throw fail("get_database") }
    defer { mongoc_database_destroy(db) }
    // Drop the temp database on every exit path (success or failure), before the client is pushed back.
    defer {
        var dropError = bson_error_t()
        if mongoc_database_drop_with_opts(db, nil, &dropError) {
            print("dropped \(dbName)")
        } else {
            stderr("drop \(dbName) failed: \(dropError.summary)")
        }
    }
    guard let coll = mongoc_client_get_collection(client, dbName, "types") else { throw fail("get_collection") }
    defer { mongoc_collection_destroy(coll) }

    let int64Value: Int64 = 9_007_199_254_740_993  // 2^53 + 1: not representable as Double
    let decimalText = "12345678901234567890.1234567890"
    let dateMs: Int64 = 1_727_517_600_123
    let blob: [UInt8] = [0x00, 0xFF, 0x10, 0x80, 0x7F, 0x00, 0x42]

    var oid = bson_oid_t()
    bson_oid_init(&oid, nil)
    var dec = bson_decimal128_t()
    guard bson_decimal128_from_string(decimalText, &dec) else { throw fail("decimal128_from_string") }

    let nested = Doc().utf8("city", "Zürich — 東京 🦬").doc("deeper", Doc().int64("n", -1).bool("t", true))
    let array = Doc().int32("0", 1).utf8("1", "two").double("2", 3.5).doc("3", Doc().int32("k", 4))

    let doc = Doc()
    precondition(bson_append_oid(doc.ptr, "_id", -1, &oid))
    doc.int32("int32", Int32.min)
    doc.int64("int64", int64Value)
    doc.double("double", 0.1)
    precondition(bson_append_decimal128(doc.ptr, "decimal", -1, &dec))
    precondition(bson_append_date_time(doc.ptr, "date", -1, dateMs))
    precondition(bson_append_oid(doc.ptr, "oid", -1, &oid))
    precondition(
        blob.withUnsafeBufferPointer {
            bson_append_binary(doc.ptr, "binary", -1, BSON_SUBTYPE_BINARY, $0.baseAddress, UInt32($0.count))
        })
    precondition(bson_append_regex(doc.ptr, "regex", -1, "^bison.*$", "im"))
    doc.doc("nested", nested)
    doc.array("array", array)

    do {
        let reply = Reply()
        guard mongoc_collection_insert_one(coll, doc.ro, nil, reply.ptr, &error) else {
            throw fail("insert_one: \(error.summary)")
        }
    }
    print("inserted: \(canonicalEJSON(doc.ro))")

    // 3. Find it back with the cancellation-relevant knobs: socket timeout + maxTimeMS + comment.
    let maxTimeMS: Int32 = 5000
    mongoc_client_set_sockettimeoutms(client, maxTimeMS + 5000)
    defer { mongoc_client_set_sockettimeoutms(client, cmongo_default_sockettimeoutms()) }

    let filter = Doc()
    precondition(bson_append_oid(filter.ptr, "_id", -1, &oid))
    let opts = Doc().int32("maxTimeMS", maxTimeMS).utf8("comment", "bison:s1")
    guard let cursor = mongoc_collection_find_with_opts(coll, filter.ro, opts.ro, nil) else {
        throw fail("find_with_opts")
    }
    defer { mongoc_cursor_destroy(cursor) }

    var found: Doc?
    var next: UnsafePointer<bson_t>?
    while mongoc_cursor_next(cursor, &next) {
        found = Doc(copying: next!)  // copy immediately; `next` is only valid until the next call
    }
    if mongoc_cursor_error(cursor, &error) { throw fail("cursor: \(error.summary)") }
    guard let found else { throw fail("document not found") }

    print("found (canonical EJSON): \(canonicalEJSON(found.ro))")
    print("found (relaxed EJSON):   \(relaxedEJSON(found.ro))")

    var it = try find(found.ro, "int64")
    try expect(bson_iter_type(&it) == BSON_TYPE_INT64, "int64 keeps BSON type int64")
    try expect(bson_iter_int64(&it) == int64Value, "int64 == 9007199254740993 exactly")

    it = try find(found.ro, "decimal")
    var got = bson_decimal128_t()
    try expect(
        bson_iter_type(&it) == BSON_TYPE_DECIMAL128 && bson_iter_decimal128(&it, &got), "decimal keeps type decimal128")
    let gotText = decimalString(got)
    try expect(gotText == decimalText, "decimal128 == \(decimalText) (got \(gotText))")

    it = try find(found.ro, "int32")
    try expect(bson_iter_type(&it) == BSON_TYPE_INT32 && bson_iter_int32(&it) == Int32.min, "int32 == Int32.min")
    it = try find(found.ro, "double")
    try expect(bson_iter_type(&it) == BSON_TYPE_DOUBLE && bson_iter_double(&it) == 0.1, "double == 0.1")
    it = try find(found.ro, "date")
    try expect(
        bson_iter_type(&it) == BSON_TYPE_DATE_TIME && bson_iter_date_time(&it) == dateMs, "date keeps milliseconds")
    it = try find(found.ro, "oid")
    try expect(bson_oid_equal(bson_iter_oid(&it), &oid), "ObjectId equal")
    it = try find(found.ro, "binary")
    var subtype = BSON_SUBTYPE_USER
    var binLen: UInt32 = 0
    var binPtr: UnsafePointer<UInt8>?
    bson_iter_binary(&it, &subtype, &binLen, &binPtr)
    try expect(
        subtype == BSON_SUBTYPE_BINARY && Array(UnsafeBufferPointer(start: binPtr, count: Int(binLen))) == blob,
        "binary bytes + subtype")
    it = try find(found.ro, "regex")
    var reOpts: UnsafePointer<CChar>?
    let re = String(cString: bson_iter_regex(&it, &reOpts))
    try expect(re == "^bison.*$" && String(cString: reOpts!) == "im", "regex pattern + options")

    // Strongest check: the stored document is byte-identical (types, key order, nesting).
    try expect(
        bson_equal(doc.ro, found.ro) && doc.ptr.pointee.len == found.ptr.pointee.len,
        "whole document byte-identical (\(found.ptr.pointee.len) bytes)")

    // 4. Error API v2: server errors come back with domain MONGOC_ERROR_SERVER and the server code.
    do {
        let cmd = Doc().int32("bisonNoSuchCommand", 1)
        guard !mongoc_client_command_simple(client, "admin", cmd.ro, nil, nil, &error) else {
            throw fail("unknown command unexpectedly succeeded")
        }
        print("unknown command error: \(error.summary)")
        try expect(
            error.domain == MONGOC_ERROR_SERVER.rawValue && error.code == 59,
            "error API v2: domain SERVER, code 59 CommandNotFound")
    }

    // 5. maxTimeMS actually enforced server-side (code 50 MaxTimeMSExpired).
    do {
        let where_ = Doc().utf8("$where", "sleep(200) || true")
        let o = Doc().int32("maxTimeMS", 1).utf8("comment", "bison:s1")
        guard let c = mongoc_collection_find_with_opts(coll, where_.ro, o.ro, nil) else { throw fail("find") }
        defer { mongoc_cursor_destroy(c) }
        var d: UnsafePointer<bson_t>?
        while mongoc_cursor_next(c, &d) {}
        guard mongoc_cursor_error(c, &error) else { throw fail("maxTimeMS=1 query unexpectedly succeeded") }
        print("maxTimeMS error: \(error.summary)")
        try expect(
            error.domain == MONGOC_ERROR_SERVER.rawValue && error.code == 50, "maxTimeMS → code 50 MaxTimeMSExpired")
    }

}

/// TLS negative check: tls=true against a plain-TCP server must fail cleanly (an error, not a crash/hang).
func tlsNegativeCheck(_ uriString: String) throws {
    var error = bson_error_t()
    guard let uri = mongoc_uri_new_with_error(uriString, &error) else { throw fail("bad URI: \(error.summary)") }
    defer { mongoc_uri_destroy(uri) }
    mongoc_uri_set_option_as_bool(uri, MONGOC_URI_TLS, true)
    mongoc_uri_set_option_as_int32(uri, MONGOC_URI_SERVERSELECTIONTIMEOUTMS, 3000)
    mongoc_uri_set_option_as_int32(uri, MONGOC_URI_CONNECTTIMEOUTMS, 2000)
    guard let client = mongoc_client_new_from_uri_with_error(uri, &error) else {
        throw fail("tls client: \(error.summary)")
    }
    defer { mongoc_client_destroy(client) }
    guard mongoc_client_set_error_api(client, 2) else { throw fail("client set_error_api(2)") }
    let cmd = Doc().int32("ping", 1)
    let start = Date()
    guard !mongoc_client_command_simple(client, "admin", cmd.ro, nil, nil, &error) else {
        throw fail("tls=true against a non-TLS server unexpectedly succeeded")
    }
    let elapsed = Date().timeIntervalSince(start)
    print("tls=true vs plain server: \(error.summary) [\(String(format: "%.2f", elapsed))s]")
    try expect(error.domain != 0 && elapsed < 10, "TLS misconfiguration → clean error, no crash/hang")
}

/// Optional TLS positive check: MONGODB_TLS_URI (tls=true&tlsCAFile=...) must complete a real handshake with
/// our static OpenSSL and run `ping`. Skipped when the variable is unset.
func tlsPositiveCheck() throws {
    guard let uriString = ProcessInfo.processInfo.environment["MONGODB_TLS_URI"], !uriString.isEmpty else {
        print("tls positive check: skipped (MONGODB_TLS_URI not set)")
        return
    }
    var error = bson_error_t()
    guard let uri = mongoc_uri_new_with_error(uriString, &error) else { throw fail("bad TLS URI: \(error.summary)") }
    defer { mongoc_uri_destroy(uri) }
    mongoc_uri_set_option_as_int32(uri, MONGOC_URI_SERVERSELECTIONTIMEOUTMS, 5000)
    guard let client = mongoc_client_new_from_uri_with_error(uri, &error) else { throw fail("tls client: \(error.summary)") }
    defer { mongoc_client_destroy(client) }
    guard mongoc_client_set_error_api(client, 2) else { throw fail("client set_error_api(2)") }
    let reply = Reply()
    // Bind the command to a `let`: an inline `Doc().int32(...).ro` temporary is released right after `.ro`
    // is evaluated, before the C call runs (use-after-free; seen here as server error 186 because the freed
    // bson_t was reused for the driver's handshake doc). MongoCore must scope C pointers with
    // withExtendedLifetime / closure-based accessors, never hand out raw pointers from temporaries.
    let cmd = Doc().int32("ping", 1)
    let ok = withExtendedLifetime(cmd) {
        mongoc_client_command_simple(client, "admin", cmd.ro, nil, reply.ptr, &error)
    }
    guard ok else { throw fail("TLS ping failed: \(error.summary)") }
    print("tls ping reply: \(canonicalEJSON(reply.ro))")
    try expect(true, "TLS handshake + ping over tls=true")
}

let status: Int32
do {
    try run()
    try tlsNegativeCheck(ProcessInfo.processInfo.environment["MONGODB_URI"]!)
    try tlsPositiveCheck()
    print("S1 SMOKE: PASS")
    status = 0
} catch {
    stderr("S1 SMOKE: FAIL — \(error)")
    status = 1
}
mongoc_cleanup()
exit(status)
