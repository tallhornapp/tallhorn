# Spike S1: CMongo build + connect

**Status:** passed for local deployments (2026-09-28). Atlas/SRV and self-signed TLS are still open (see below).
**Question:** can we build a universal static libmongoc 2.5 + OpenSSL 3 + zstd XCFramework and use it from Swift 6?

## Build

- `app/scripts/build-cmongo.sh` pins libmongoc/libbson 2.5.5, OpenSSL 3.5.8 and zstd 1.5.7, with SHA-256 checks on every source tarball.
- It produces `app/Vendor/CMongo.xcframework`, a single `macos-arm64_x86_64` slice with a universal `libCMongo.a`, plus a zip and checksum.
- The headers live in `Headers/CMongo/`, and the module map is nested so it can't collide with other modules.
- `OPENSSLDIR` is baked as `/var/empty/cmongo-openssl`. OpenSSL therefore never reads a system config or store, and trust comes only from `TLSTrustStore`'s PEM (`tlsCAFile`).
- SwiftPM only accepts a binary target inside the package, so `MongoKit/Vendor` is a symlink to `app/Vendor`.

## Results

The smoke test (`app/spikes/s1-cmongo`, `swift run -c release s1-smoke`) ran against a local MongoDB 8.0 replica set (mongodb-runner):

| Check | Result |
|---|---|
| `hello` (maxWireVersion 25, setName) | ✅ |
| Every tricky type round-trips byte-identically: Int64 2⁵³+1, Decimal128, Int32.min, dates with ms, ObjectId, binary, regex, unicode, nested/array | ✅ 291 bytes identical |
| Error API v2: unknown command → domain SERVER (17), code 59 | ✅ |
| `maxTimeMS` enforced server-side → code 50 | ✅ |
| `tls=true` against a plain server → clean error (domain 15, code 13053), no crash or hang | ✅ |
| Linked dependencies | Only system libraries (libSystem, libresolv, Foundation, Swift runtime) |
| Size | `libCMongo.a` is 27 MB universal (unstripped archive). The linked release smoke binary is **6.2 MB for arm64**, so about 12 MB universal, at the edge of the ≤ 12 MB budget. Re-measure on the stripped Release app. |

MongoCore now wraps CMongo (`MongoPool`, `MongoWorker` on a `ThreadExecutor`, `MongoError`). Its integration tests repeat the key checks through the real API.

## Findings that shaped MongoCore

- **Temporaries and C pointers:** an inline `Doc().int32(...).ro` temporary is freed before the C call runs. That caused a use-after-free, which showed up as server error 186. MongoCore never hands out raw pointers; `BSONDocument.withBSON { }` scopes them.
- **Replies:** reply out-parameters must be caller-owned, 128-byte-aligned storage that is `bson_init`ed (`ReplyStorage`), not `bson_new()`, or the heap struct leaks.
- **Macros:** `MONGOC_DEFAULT_SOCKETTIMEOUTMS` is an expression macro Swift can't import, so `CMongo.h` has `cmongo_default_sockettimeoutms()`.
- **Catalog:** `listCollections` includes `system.views` once a view exists. BisonDriver hides `system.*`.

## Still open

- Atlas: TLS plus `mongodb+srv` via dnssd (`SeedListResolver`), and the exported trust PEM against a public CA.
- A self-signed TLS server using a user-chosen CA (the `MONGODB_TLS_URI` positive check in the smoke test).
- Under the App Sandbox: moved to S8 by ADR 0016.
