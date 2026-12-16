---
name: mongo-driver
description: Rules for Bison's MongoDB layer — the CMongo XCFramework (libmongoc 2.x/libbson/OpenSSL), MongoCore Swift wrapper (MongoRuntime, MongoPool, thread-pinned MongoWorker, cursors, EJSON, errors, APM), BSONCore (pure-Swift BSON, Decimal128, shell syntax), SRV via dnssd, TLS trust store, SSH-tunnel URI rewriting, and layered cancellation. Use when touching app/Packages/MongoKit, BisonDriver, app/scripts/build-cmongo.sh, anything that calls mongoc_*/bson_*, or when handling BSON values, EJSON import/export, connection errors, or query cancellation.
---

# MongoDB driver layer

Design: `docs/ARCHITECTURE.md` §4. The C API is documented at https://mongoc.org, and headers are in `app/Vendor/CMongo.xcframework/*/Headers/CMongo/`.

## Non-negotiables

1. **C stays in MongoCore.** No `OpaquePointer`, `bson_t` or `mongoc_*` symbols in public API, and none imported by any other module. Public types are `Sendable` values.
2. **Thread affinity.** A `mongoc_client_t`, and every cursor, session, change stream or bulk operation created from it, is used **only on its worker's thread**.
   - `MongoWorker` actors run on a `ThreadExecutor` (one dedicated `Thread`).
   - Never `await` in the middle of a sequence of C calls.
   - Never pass these pointers out of the actor.
   - `ThreadExecutor.checkIsolated()` traps in Debug if this is violated.
3. **Workers ≤ `maxPoolSize` (8).** `mongoc_client_pool_pop` must never block. MongoSwift deadlocked this way.
4. **Copy immediately.** `const bson_t *` from `mongoc_cursor_next`, callback events and replies is only valid until the next call. Copy the bytes into `BSONDocument(bytes:)` at once. Always `bson_destroy` reply out-params, even on failure.
5. **Configure the pool before the first pop:**
   - `mongoc_client_pool_set_error_api(pool, 2)` (**required**; v1 is still the default)
   - APM callbacks
   - `appname` / metadata
   - SSL options with `ca_file` from `TLSTrustStore`
   - structured log options
   - the OIDC callback (v1.0)
6. **`mongoc_init()` once** (`MongoRuntime.shared`), with the log handler installed before it. Otherwise the default handler prints to stdout.
7. **Exact BSON.** Never convert through `Double`, `JSONSerialization` or `Codable` defaults. Int64 and Decimal128 stay exact, dates are Int64 milliseconds, key order is preserved, and duplicate keys are preserved as read. Decimal128 ↔ string goes through libbson (`bson_decimal128_to_string` / `bson_decimal128_from_string`).
8. **EJSON:**
   - **Canonical** for editing round-trips and MCP inputs.
   - **Relaxed** for display and export when the user picks it.
   - Relaxed loses the distinction between int32, int64 and double, so never re-import relaxed output as if it were exact.
   - Use `bson_as_json_with_opts(…, maxLen)` for previews and `bson_json_reader` for streaming NDJSON import.
9. **Validate untrusted BSON.** Run `bson_validate_with_error_and_offset` (UTF-8, empty keys, corrupt) on imported and edited documents. For keys containing `$` or `.`, warn instead of rejecting, because the server allows some of them.

## Cancellation (libmongoc has no timeoutMS/CSOT and no cross-thread interrupt)

Every operation gets an `OperationContext {id, comment: "tallhorn:<id>", maxTimeMS, clientDeadline}`:
1. `maxTimeMS` on the command.
2. `mongoc_client_set_sockettimeoutms(maxTimeMS + 5s)` around the call, reset afterwards.
3. Cursor loops check the cancellation token between batches, then call `mongoc_cursor_destroy` (which sends killCursors).
4. For an in-flight call, the control worker runs `$currentOp {comment}` → `killOp`.
5. As a last resort, resume the caller with `CancellationError`, mark the worker *draining*, and start a replacement.
6. Change streams set `maxAwaitTimeMS = 1000`.

Every new operation must be cancellable through these layers. Test with a slow `$where`-free COLLSCAN on 1M documents in `TestCluster`, and assert the op disappears from `$currentOp`.

## Connecting (ConnectionOpener)

- **SRV:** resolve `_mongodb._tcp.<host>` (SRV) and the host's TXT record with **dnssd** (`DNSServiceQueryRecord`) in `SRVResolver`.
  - Enforce the rules: the parent domain must match; TXT may only set `authSource`, `replicaSet` and `loadBalanced`; `tls` defaults to true.
  - Rewrite to a `mongodb://` seed list.
  - If that fails, fall back to libmongoc's SRV resolution.
  - libresolv ignores VPN and split DNS, which is why dnssd comes first.
- **TLS:** OpenSSL can't read the Keychain.
  - `TLSTrustStore` exports `SecTrustCopyAnchorCertificates` plus user and admin trust-settings certificates plus any user-chosen CA to PEM, and passes it as `ca_file`.
  - It is regenerated at launch and when the keychain changes.
  - Without `ca_file`, OpenSSL looks in the build machine's `OPENSSLDIR`, which is wrong on users' Macs.
- **SSH tunnel:** rewrite to `127.0.0.1:<local port>`, add `directConnection=true`, drop `replicaSet`, and add `serverSelectionTimeoutMS` ≈ 10000. TLS through a tunnel needs `tlsAllowInvalidHostnames`. Offer it with an explanation; never apply it silently.
- **Error mapping:** map `MongoError` (domain, code, codeName, labels, reply) → `Problem`, which has a title, an explanation and a recovery suggestion. Map at least:
  - auth failed (18)
  - host unreachable
  - server selection timeout
  - TLS handshake
  - SRV/DNS
  - IP access list on Atlas (a timeout plus `*.mongodb.net`)
  - `maxTimeMS` exceeded (50)
  - unauthorized (13)
  - document validation (121)
  - duplicate key (11000)

## Useful libmongoc 2.x API (1.x names were removed)

| Need | Use |
|---|---|
| find | `mongoc_collection_find_with_opts(coll, filter, opts{projection,sort,skip,limit,batchSize,maxTimeMS,comment,hint,collation,allowDiskUse}, rp)` |
| aggregate | `mongoc_collection_aggregate(coll, MONGOC_QUERY_NONE, pipeline, opts, rp)` |
| list | `mongoc_client_find_databases_with_opts(client, {nameOnly, authorizedDatabases:true})`, `mongoc_database_find_collections_with_opts(db, {authorizedCollections:true})` |
| counts | `mongoc_collection_estimated_document_count` (fast); `mongoc_collection_count_documents` with a `limit` of 10001 → "10,000+" |
| commands | `mongoc_client_read_command_with_opts` / `_write_` / `_command_with_opts`. Wrap cursor replies with `mongoc_cursor_new_from_command_reply_with_opts` |
| explain | Send `{explain: {…}, verbosity: "executionStats"}` as a command (there is no helper) |
| indexes | `mongoc_collection_create_indexes_with_opts` + `mongoc_index_model_new`, `…find_indexes_with_opts`, `…drop_index_with_opts` |
| bulk (8.0+) | `mongoc_client_bulkwrite_*`; otherwise `mongoc_collection_create_bulk_operation_with_opts` |
| sessions | `mongoc_client_start_session`, `mongoc_client_session_append(session, &opts)`, `_with_transaction` |
| APM | `mongoc_apm_callbacks_new`, `mongoc_apm_set_command_started_cb/succeeded/failed`. The driver redacts only auth and user commands; apply `RedactionRules` yourself |

**Removed in 2.x:** `mongoc_collection_find`, `mongoc_collection_count*`, `mongoc_client_get_database_names`, `bson_as_json`. Include `<bson/bson.h>` and `<mongoc/mongoc.h>`. Swift can't call `BCON_*`; use `BSONDocumentBuilder`.

## Building CMongo

`app/scripts/build-cmongo.sh` is pinned by tag. Required flags:
```
ENABLE_SSL=OPENSSL ENABLE_SASL=OFF ENABLE_SHM_COUNTERS=OFF ENABLE_SNAPPY=OFF ENABLE_ZSTD=ON
ENABLE_ZLIB=BUNDLED ENABLE_SRV=ON ENABLE_SHARED=OFF CMAKE_OSX_DEPLOYMENT_TARGET=15.0
```
`ENABLE_SHM_COUNTERS` defaults to ON on arm64 and uses `shm_open`, which breaks in a sandbox.

- OpenSSL is built per architecture with `-mmacosx-version-min=15.0`. Don't use Homebrew's libraries; they target a newer OS.
- `zstd` needs `pkg-config` at build time.
- The module map is nested at `Headers/CMongo/module.modulemap` and autolinks `resolv`, Security and CoreFoundation.
- Bump versions only in the script, and record the checksum in `Package.swift`. After every bump, run the full integration matrix and update the Acknowledgements.

## Tests

- BSONCore: the official `bson-corpus` and `extended-json` fixtures, plus fuzzing the reader. It must never crash on malformed bytes.
- MongoCore: functional tests against `TestCluster` for every BSON type round-trip (compare bytes), paging, every cancellation layer, error mapping, APM redaction.
- Use **`swift-concurrency`** for executor, actor and Sendable questions, and **`bison-testing`** for test mechanics.
