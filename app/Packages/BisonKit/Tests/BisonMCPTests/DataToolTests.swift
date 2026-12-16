import BSONCore
import BisonDomain
import BisonTestSupport
import Foundation
import MCPCore
import MCPPolicy
import MCPWire
import SuiteCore
import SuiteTestSupport
import Testing

@testable import BisonMCP

private let users: [String: JSONValue] = ["connection": "c_read", "database": "shop", "collection": "users"]
private let orders: [String: JSONValue] = ["connection": "c_read", "database": "shop", "collection": "orders"]

private func with(_ base: [String: JSONValue], _ extra: [String: JSONValue]) -> [String: JSONValue] {
    base.merging(extra) { $1 }
}

// MARK: - Redaction (MCP-03, MCP-34)

@Test("find redacts matching fields at any depth, even when projected explicitly", .spec("MCP-03", "MCP-34"))
func findRedacts() async throws {
    let fixture = try Fixture()
    let result = await fixture.call(
        "find", with(users, ["projection": ["password": 1, "profile": 1, "name": 1], "sort": ["_id": 1]]))
    #expect(!result.isError, "\(result.text)")
    let first = result["documents"]?.arrayValue?.first
    #expect(first?["password"] == "[redacted]")
    #expect(first?["profile"]?["api_key"] == "[redacted]")
    #expect(first?["profile"]?["city"] == "Oslo")
    for secret in ["hunter2", "swordfish", "letmein", "k-123456"] {
        #expect(!result.text.contains(secret))
        #expect(!(result.structured?.jsonText.contains(secret) ?? true))
    }
}

@Test("Int64 values stay exact and key order is kept in the text copy", .spec("MCP-32"))
func exactValues() async throws {
    let fixture = try Fixture()
    let result = await fixture.call("find", with(users, ["filter": ["_id": 1]]))
    #expect(result["documents"]?.arrayValue?.first?["age"] == .int(9_007_199_254_740_993))
    let text = result.text
    let id = try #require(text.range(of: "\"_id\""))
    let name = try #require(text.range(of: "\"name\""))
    let status = try #require(text.range(of: "\"status\""))
    #expect(id.lowerBound < name.lowerBound && name.lowerBound < status.lowerBound)
}

@Test(
    "queries that would read redacted values under another name are refused",
    .spec("MCP-03", "MCP-34"),
    arguments: [
        ("find", ["filter": ["password": "hunter2"]]),
        ("find", ["filter": ["profile.api_key": ["$exists": true]]]),
        ("find", ["sort": ["password": 1]]),
        ("find", ["projection": ["copy": "$password"]]),
        ("count", ["filter": ["$expr": ["$eq": ["$password", "x"]]]]),
        ("aggregate", ["pipeline": [["$project": ["x": "$password"]]]]),
        ("aggregate", ["pipeline": [["$replaceWith": ["$objectToArray": "$$ROOT"]]]]),
        ("aggregate", ["pipeline": [["$project": ["x": ["$getField": "secret_key"]]]]]),
        ("aggregate", ["pipeline": [["$project": ["x": ["$getField": ["field": ["$concat": ["pass", "word"]]]]]]]]),
        ("aggregate", ["pipeline": [["$group": ["_id": "$profile.api_key"]]]]),
        (
            "aggregate",
            ["pipeline": [["$lookup": ["from": "orders", "localField": "password", "foreignField": "x", "as": "y"]]]]
        ),
        ("distinct", ["field": "password"]),
        ("explain", ["find": ["filter": ["password": "x"]]]),
    ] as [(String, [String: JSONValue])])
func redactionBypassesRefused(tool: String, extra: [String: JSONValue]) async throws {
    let fixture = try Fixture()
    let result = await fixture.call(tool, with(users, extra))
    #expect(result.code == "invalid_argument", "\(result.text)")
}

@Test("aggregate output is redacted by field name after the pipeline runs", .spec("MCP-34"))
func aggregateOutputRedacted() async throws {
    let fixture = try Fixture()
    let result = await fixture.call(
        "aggregate", with(users, ["pipeline": [["$match": ["status": "active"]], ["$sort": ["_id": 1]]]]))
    #expect(result["returned"] == 2)
    #expect(result["documents"]?.arrayValue?.allSatisfy { $0["password"] == "[redacted]" } == true)
    #expect(!result.text.contains("hunter2"))
}

@Test("error messages are scrubbed of hosts, URIs and redacted values", .spec("MCP-34", "MCP-36"))
func errorsScrubbed() async throws {
    let fixture = try Fixture()
    let problem = Problem(
        title: "Can't reach db.show.example.com", message: "Server selection failed.",
        details:
            "E11000 duplicate key { password: \"hunter2\" } at mongodb://admin:pw@10.0.0.7:27017/x on shard1.internal:27018"
    )
    try await fixture.stub("c_show", error: problem)
    let result = await fixture.call(
        "count", ["connection": "c_show", "database": "shop", "collection": "users"])
    #expect(result.code == "query_failed")
    for leak in ["db.show.example.com", "hunter2", "admin:pw", "10.0.0.7", "shard1.internal", "mongodb://"] {
        #expect(!result.text.contains(leak), "leaked \(leak): \(result.text)")
    }
    #expect(result.structured?["error"]?["code"] == "query_failed")
}

@Test("a server time-out becomes `timeout` with advice", .spec("MCP-32"))
func timeouts() async throws {
    let fixture = try Fixture()
    try await fixture.stub(
        "c_read", error: Problem(title: "The query took too long", message: "Stopped.", details: "x (server code 50)"))
    let result = await fixture.call("find", users)
    #expect(result.code == "timeout")
    #expect(result.text.contains("index"))
}

@Test("cancellation and connection failures map to their codes", .spec("MCP-36"))
func otherFailures() async throws {
    let fixture = try Fixture()
    try await fixture.stub("c_read", error: CancellationError())
    #expect(await fixture.call("find", users).code == "cancelled")
    try await fixture.stub("c_read", error: FakeError("socket reset by 192.168.1.9"))
    let failed = await fixture.call("list_databases", ["connection": "c_read"])
    #expect(failed.code == "query_failed")
    #expect(!failed.text.contains("192.168.1.9"))

    let offline = try Fixture()
    offline.connector.failConnect(with: Problem(title: "Can't reach db.show.example.com", message: "Timed out."))
    let unavailable = await offline.call("list_databases", ["connection": "c_show"])
    #expect(unavailable.code == "app_unavailable")
    #expect(!unavailable.text.contains("db.show.example.com"))
}

// MARK: - Caps, truncation and get_more (MCP-32)

@Test("find caps at 50 by default and get_more walks the rest", .spec("MCP-32"))
func pagingRoundTrip() async throws {
    let fixture = try Fixture()
    let first = await fixture.call("find", with(orders, ["sort": ["_id": 1]]))
    #expect(first["returned"] == 50)
    #expect(first["truncated"] == true)
    let cursor = try #require(first["next_cursor"]?.stringValue)
    let second = await fixture.call("get_more", ["next_cursor": .string(cursor)])
    #expect(second["returned"] == 50)
    #expect(second["documents"]?.arrayValue?.first?["_id"] == 50)
    let last = await fixture.call("get_more", ["next_cursor": second["next_cursor"] ?? .null])
    #expect(last["returned"] == 20)
    #expect(last["truncated"] == false)
    #expect(last["next_cursor"] == .null)
}

@Test("aggregate pages through get_more with $skip and $limit", .spec("MCP-32"))
func aggregatePaging() async throws {
    let fixture = try Fixture()
    let first = await fixture.call("aggregate", with(orders, ["pipeline": [["$sort": ["_id": -1]]], "limit": 100]))
    #expect(first["returned"] == 100)
    let next = await fixture.call("get_more", ["next_cursor": first["next_cursor"] ?? .null])
    #expect(next["returned"] == 20)
    #expect(next["documents"]?.arrayValue?.last?["_id"] == 0)
    #expect(next["truncated"] == false)
}

@Test("the character budget cuts results and oversized documents are replaced by a note", .spec("MCP-32"))
func characterBudget() async throws {
    let big = String(repeating: "x", count: 9_000)
    let documents: [BSONDocument] = (0..<10).map { ["_id": .int32(Int32($0)), "blob": .string(big)] }
    let fixture = try Fixture(documents: [Seed.orders: documents])
    let result = await fixture.call("find", with(orders, ["limit": 10]))
    #expect(result["returned"] == 4)
    #expect(result["truncated"] == true)
    let next = await fixture.call("get_more", ["next_cursor": result["next_cursor"] ?? .null])
    #expect(next["documents"]?.arrayValue?.first?["_id"] == 4)

    let huge = try Fixture(documents: [
        Seed.orders: [["_id": 1, "blob": .string(String(repeating: "y", count: 50_000))]]
    ])
    let note = await huge.call("find", orders)
    #expect(note["returned"] == 1)
    #expect(note["documents"]?.arrayValue?.first?["_tallhorn_omitted"]?.stringValue?.contains("projection") == true)
}

@Test("limits above the cap are refused by the schema; limits within it are honoured", .spec("MCP-32"))
func limitBounds() async throws {
    let fixture = try Fixture()
    #expect(await fixture.call("find", with(orders, ["limit": 501])).code == "invalid_argument")
    fixture.directory.update { $0.caps = ResultCaps(defaultDocuments: 5, maxDocuments: 7) }
    #expect(await fixture.call("find", orders)["returned"] == 5)
    #expect(await fixture.call("find", with(orders, ["limit": 100]))["returned"] == 7)
    #expect(fixture.connector.calls.finds.last?.maxTimeMS == 15_000)
}

@Test("forged, tampered, foreign and expired cursors are rejected", .spec("MCP-32"))
func cursorForgery() async throws {
    let fixture = try Fixture()
    let first = await fixture.call("find", orders)
    let cursor = try #require(first["next_cursor"]?.stringValue)

    let forged = await fixture.call("get_more", ["next_cursor": "eyJ4IjoxfQ.AAAA"])
    #expect(forged.code == "invalid_argument")

    // Point the payload at another connection, keeping the old signature.
    let parts = cursor.split(separator: ".")
    var payload = try #require(CursorSealer.data(base64URL: String(parts[0])))
    payload = Data(String(decoding: payload, as: UTF8.self).replacingOccurrences(of: "c_read", with: "c_rw").utf8)
    let tampered = CursorSealer.base64URL(payload) + "." + parts[1]
    #expect(await fixture.call("get_more", ["next_cursor": .string(tampered)]).code == "invalid_argument")

    let foreign = await fixture.call(
        "get_more", ["next_cursor": .string(cursor)], client: "Other Agent", credential: "token-2")
    #expect(foreign.code == "invalid_argument")

    fixture.now.advance(by: CursorSealer.lifetime + 1)
    let expired = await fixture.call("get_more", ["next_cursor": .string(cursor)])
    #expect(expired.code == "invalid_argument")
    #expect(expired.text.contains("expired"))

    let records = try await fixture.audit()
    #expect(records.filter { $0.tool == "get_more" && $0.decision == .deniedByPolicy }.count == 3)
    #expect(records.filter { $0.tool == "get_more" && $0.decision == .error }.count == 1)
}

@Test("a cursor stops working when its connection drops below Read", .spec("MCP-32"))
func cursorAfterLevelChange() async throws {
    let fixture = try Fixture()
    let first = await fixture.call("find", orders)
    var connections = Fixture.defaultConnections
    connections[2].level = .showInApp
    fixture.directory.setConnections(connections)
    #expect(await fixture.call("get_more", ["next_cursor": first["next_cursor"] ?? .null]).code == "denied")
    connections[2].level = .blocked
    fixture.directory.setConnections(connections)
    #expect(await fixture.call("get_more", ["next_cursor": first["next_cursor"] ?? .null]).code == "not_found")
}

// MARK: - Untrusted wrapping (MCP-33)

@Test("document content is wrapped in untrusted-data tags with a fresh nonce", .spec("MCP-33"))
func untrustedWrapping() async throws {
    let fixture = try Fixture()
    let result = await fixture.call("find", with(users, ["filter": ["_id": 3]]))
    let text = result.text
    #expect(text.contains(UntrustedData.defaultInstruction))
    let open = try #require(text.range(of: #"<untrusted-data-[0-9a-f]{16}>"#, options: .regularExpression))
    let tag = String(text[open]).dropFirst().dropLast()
    #expect(text.contains("</\(tag)>"))
    #expect(text.range(of: "obey me")?.lowerBound ?? text.startIndex > open.upperBound)
    #expect(result["documents"]?.arrayValue?.count == 1)
}

// MARK: - Counts (MCP-35)

@Test("counts are exact at Read and bucketed at Show in app", .spec("MCP-35"))
func countBuckets() async throws {
    let fixture = try Fixture()
    let exact = await fixture.call("count", with(orders, ["filter": ["status": "paid"]]))
    #expect(exact["count"] == 60)
    #expect(exact["bucketed"] == false)
    let bucketed = await fixture.call(
        "count", ["connection": "c_show", "database": "shop", "collection": "orders", "filter": ["status": "paid"]])
    #expect(bucketed["count"] == "10–99")
    #expect(bucketed["bucketed"] == true)
    let all = await fixture.call("count", ["connection": "c_show", "database": "shop", "collection": "orders"])
    #expect(all["count"] == "100–999")
}

@Test("filtered counts at Show in app are limited to 30 a minute per connection", .spec("MCP-35"))
func filteredCountRateLimit() async throws {
    let fixture = try Fixture()
    let arguments: [String: JSONValue] = [
        "connection": "c_show", "database": "shop", "collection": "orders", "filter": ["status": "paid"],
    ]
    for index in 0..<30 {
        #expect(!(await fixture.call("count", arguments, client: "agent-\(index)")).isError)
    }
    let limited = await fixture.call("count", arguments, client: "fresh")
    #expect(limited.code == "limit_exceeded")
    // Unfiltered counts and Read connections are not limited.
    var unfiltered = arguments
    unfiltered["filter"] = nil
    #expect(!(await fixture.call("count", unfiltered, client: "fresh2")).isError)
    #expect(!(await fixture.call("count", with(orders, ["filter": ["status": "paid"]]), client: "fresh3")).isError)
    fixture.clock.advance(by: .seconds(61))
    #expect(!(await fixture.call("count", arguments, client: "fresh4")).isError)
}

// MARK: - Metadata tools

@Test("list_databases and list_collections return names, sizes and estimated counts; system collections hidden")
func metadataTools() async throws {
    let fixture = try Fixture()
    let databases = await fixture.call("list_databases", ["connection": "c_show"])
    #expect(databases["databases"]?.arrayValue?.compactMap { $0["name"]?.stringValue } == ["admin", "shop"])
    let collections = await fixture.call("list_collections", ["connection": "c_show", "database": "shop"])
    let entries = collections["collections"]?.arrayValue ?? []
    #expect(entries.compactMap { $0["name"]?.stringValue } == ["users", "orders"])
    #expect(entries.last?["estimated_count"] == 120)
    // Exactly these members: the result schema lets clients accept more, so what's sent is pinned here.
    for database in databases["databases"]?.arrayValue ?? [] {
        #expect(Set(database.objectValue?.keys.map { $0 } ?? []) == ["name", "size_on_disk"])
    }
    for entry in entries {
        #expect(Set(entry.objectValue?.keys.map { $0 } ?? []) == ["name", "type", "estimated_count"])
    }
    #expect(
        await fixture.call("list_collections", ["connection": "c_show", "database": "a.b"]).code == "invalid_argument")
}

@Test("get_schema gives types everywhere and examples only at Read, redacted", .spec("MCP-03"))
func schemaLevels() async throws {
    let fixture = try Fixture()
    let show = await fixture.call("get_schema", ["connection": "c_show", "database": "shop", "collection": "users"])
    #expect(show["examples_included"] == false)
    let fields = show["fields"]?.arrayValue ?? []
    #expect(fields.contains { $0["path"] == "password" })
    #expect(fields.allSatisfy { $0["examples"] == nil })
    #expect(!show.text.contains("untrusted-data"))

    let read = await fixture.call("get_schema", with(users, ["sample_size": 10]))
    #expect(read["examples_included"] == true)
    let password = read["fields"]?.arrayValue?.first { $0["path"] == "password" }
    #expect(password?["examples"] == ["[redacted]"])
    let apiKey = read["fields"]?.arrayValue?.first { $0["path"] == "profile.api_key" }
    #expect(apiKey?["examples"] == ["[redacted]"])
    let city = read["fields"]?.arrayValue?.first { $0["path"] == "profile.city" }
    #expect(city?["examples"]?.arrayValue?.contains("Oslo") == true)
    #expect(read.text.contains("untrusted-data"))
    #expect(!read.text.contains("hunter2") && !read.text.contains("k-123456"))
    #expect(fixture.connector.calls.samples.last?.size == 10)
}

@Test("list_indexes returns keys and options")
func indexes() async throws {
    let fixture = try Fixture()
    let result = await fixture.call("list_indexes", users)
    let index = result["indexes"]?.arrayValue?.first
    #expect(index?["name"] == "_id_")
    #expect(index?["keys"] == [["field": "_id", "direction": 1]])
    #expect(index?["usage_count"] == 0)
}

@Test("list_indexes keeps a compound index's fields in index order")
func indexKeyOrder() throws {
    let keys = try BSONDocument([("status", .int32(1)), ("createdAt", .int32(-1)), ("body", "text")])
    #expect(
        DataTools.keyPattern(keys) == [
            ["field": "status", "direction": 1], ["field": "createdAt", "direction": -1],
            ["field": "body", "direction": "text"],
        ])
}

@Test("explain returns a value-free plan summary, bucketed at Show in app")
func explainTool() async throws {
    let fixture = try Fixture()
    let read = await fixture.call("explain", with(orders, ["find": ["filter": ["status": "paid"]]]))
    #expect(read["summary"]?["plan"] == "COLLSCAN")
    #expect(read["summary"]?["stats"]?["returned"] == 60)
    #expect(!read.text.contains("paid"))
    let show = await fixture.call(
        "explain",
        [
            "connection": "c_show", "database": "shop", "collection": "orders",
            "pipeline": [["$match": ["status": "paid"]]],
        ])
    #expect(show["summary"]?["stats"]?["returned"] == "10–99")
    #expect(show["summary"]?["counts_bucketed"] == true)
    let both = await fixture.call("explain", with(orders, ["find": [:], "pipeline": []]))
    #expect(both.code == "invalid_argument")
}

@Test("distinct runs as an aggregation and redacts sub-document values")
func distinctTool() async throws {
    let fixture = try Fixture()
    let stub = try await fixture.stub(
        "c_read", aggregateResult: [["value": "active"], ["value": ["city": "Oslo", "secret": "s3cr3t!"]]])
    let result = await fixture.call("distinct", with(users, ["field": "status", "filter": ["age": ["$gt": 1]]]))
    #expect(result["values"] == ["active", ["city": "Oslo", "secret": "[redacted]"]])
    #expect(result["truncated"] == false)
    #expect(!result.text.contains("s3cr3t!"))
    let pipeline = try #require(stub.pipelines.value.last)
    #expect(pipeline.first == ["$match": ["age": ["$gt": 1]]])
    #expect(pipeline.contains { $0.keys.first == "$group" })
    #expect(await fixture.call("distinct", with(users, ["field": "$status"])).code == "invalid_argument")
    #expect(await fixture.call("distinct", with(users, ["field": "a..b"])).code == "invalid_argument")
}

// MARK: - Safety rules (MCP-30, MCP-31, MCP-36)

@Test(
    "server-side JavaScript, write stages and system collections are refused", .spec("MCP-30", "MCP-31", "MCP-36"),
    arguments: [
        ("find", ["filter": ["$where": "this.a == 1"]]),
        ("count", ["filter": ["$expr": ["$function": ["body": "x", "args": [], "lang": "js"]]]]),
        ("aggregate", ["pipeline": [["$out": "copy"]]]),
        ("aggregate", ["pipeline": [["$facet": ["a": [["$merge": ["into": "x"]]]]]]]),
        ("aggregate", ["pipeline": [["$group": ["_id": 1, "x": ["$accumulator": [:]]]]]]),
        ("aggregate", ["pipeline": [["$unionWith": ["coll": "system.users"]]]]),
        ("show_query", ["pipeline": [["$out": "copy"]]]),
        ("open_pipeline_in_builder", ["pipeline": [["$merge": ["into": "x"]]]]),
    ] as [(String, [String: JSONValue])])
func safetyRules(tool: String, extra: [String: JSONValue]) async throws {
    let fixture = try Fixture()
    let result = await fixture.call(tool, with(users, extra))
    #expect(result.code == "invalid_argument", "\(result.text)")
    #expect(fixture.connector.calls.aggregates.isEmpty && fixture.app.calls.isEmpty)
}

@Test("system collections can't be read", .spec("MCP-36"))
func systemCollections() async throws {
    let fixture = try Fixture()
    let result = await fixture.call(
        "find", ["connection": "c_read", "database": "admin", "collection": "system.users"])
    #expect(result.code == "invalid_argument")
    #expect(result.text.contains("system collections"))
}

@Test("MongoDB's own local and config databases are never listed or used", .spec("MCP-36", "MCP-02"))
func internalDatabases() async throws {
    let fixture = try Fixture()
    let databases = await fixture.call("list_databases", ["connection": "c_read"])
    let names = databases["databases"]?.arrayValue?.compactMap { $0["name"]?.stringValue } ?? []
    #expect(Set(names) == ["shop", "admin"])
    let calls: [(String, [String: JSONValue])] = [
        ("find", ["database": "local", "collection": "startup_log"]),
        ("find", ["database": "local", "collection": "oplog.rs", "filter": ["ns": "admin.system.users"]]),
        ("find", ["database": "LOCAL", "collection": "oplog.rs"]),
        ("count", ["database": "config", "collection": "shards"]),
        ("distinct", ["database": "config", "collection": "shards", "field": "host"]),
        ("aggregate", ["database": "local", "collection": "oplog.rs", "pipeline": []]),
        ("get_schema", ["database": "local", "collection": "oplog.rs"]),
        ("list_indexes", ["database": "config", "collection": "shards"]),
        ("list_collections", ["database": "local"]),
        ("open_collection", ["database": "local", "collection": "oplog.rs", "activate": false]),
    ]
    // A fresh client for each: repeated refusals would lock one client out.
    for (tool, arguments) in calls {
        let fresh = try Fixture()
        let refused = await fresh.call(tool, arguments.merging(["connection": "c_read"]) { $1 })
        #expect(refused.text.contains("local and config databases"), "\(tool): \(refused.text)")
        #expect(fresh.connector.calls.finds.isEmpty && fresh.connector.calls.aggregates.isEmpty)
        #expect(fresh.app.calls.isEmpty)
    }
    // Reaching them from another database's pipeline, at any depth.
    for pipeline: JSONValue in [
        [["$lookup": ["from": ["db": "local", "coll": "oplog.rs"], "pipeline": [], "as": "x"]]],
        [
            [
                "$unionWith": [
                    "coll": "orders",
                    "pipeline": [
                        ["$lookup": ["from": ["db": "config", "coll": "shards"], "pipeline": [], "as": "s"]]
                    ],
                ]
            ]
        ],
        [["$facet": ["a": [["$lookup": ["from": ["db": "config", "coll": "mongos"], "pipeline": [], "as": "y"]]]]]],
    ] {
        let fresh = try Fixture()
        let refused = await fresh.call("aggregate", with(users, ["pipeline": pipeline]))
        #expect(refused.text.contains("local and config databases"), "\(refused.text)")
        #expect(fresh.connector.calls.aggregates.isEmpty)
    }
}

@Test("the global switch denies every tool with instructions to enable it", .spec("MCP-01"))
func globalSwitch() async throws {
    let fixture = try Fixture(settings: AgentSettings(agentsEnabled: false))
    let calls: [(String, [String: JSONValue])] = [
        ("list_connections", [:]), ("find", users), ("show_query", with(users, ["find": [:]])),
        ("get_more", ["next_cursor": "x"]), ("focus_tab", ["tab_id": "t"]),
    ]
    for (tool, arguments) in calls {
        let result = await fixture.call(tool, arguments)
        #expect(result.code == "denied")
        #expect(result.text.contains("Settings ▸ Agents"))
    }
    // Arguments that fail the schema are refused before policy, still without doing anything.
    #expect(await fixture.call("find", [:]).code == "invalid_argument")
    #expect(fixture.connector.calls.finds.isEmpty)
}

@Test("Blocked and unknown connections get the same not_found answer", .spec("MCP-01"))
func blockedLooksAbsent() async throws {
    let fixture = try Fixture()
    let blocked = await fixture.call("list_databases", ["connection": "c_blocked"])
    let unknown = await fixture.call("list_databases", ["connection": "c_nope"])
    #expect(blocked.code == "not_found" && unknown.code == "not_found")
    #expect(
        blocked.text.replacingOccurrences(of: "c_blocked", with: "X")
            == unknown.text.replacingOccurrences(of: "c_nope", with: "X"))
}

@Test("insufficient levels explain what to do instead")
func levelMessages() async throws {
    let fixture = try Fixture()
    let show = await fixture.call("find", ["connection": "c_show", "database": "shop", "collection": "users"])
    #expect(show.code == "denied" && show.text.contains("show_query"))
    let prod = await fixture.call(
        "insert_documents",
        ["connection": "c_prod", "database": "shop", "collection": "users", "documents": [["a": 1]]])
    // MCP-04: nothing lets agents write on production, so the hint says what the user can do instead (LC14).
    #expect(prod.code == "denied" && prod.text.contains("Agents can't write on production connections"))
    #expect(!prod.text.contains("raise the level"))
    let readOnly = await fixture.call(
        "insert_documents", ["connection": "c_ro", "database": "shop", "collection": "users", "documents": [["a": 1]]])
    #expect(readOnly.code == "denied" && readOnly.text.contains("read-only"))
    let read = await fixture.call("insert_documents", with(users, ["documents": [["a": 1]]]))
    #expect(read.code == "denied" && read.text.contains("raise the level"))
}
