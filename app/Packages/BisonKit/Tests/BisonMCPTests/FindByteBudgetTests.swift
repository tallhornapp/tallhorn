import BSONCore
import BisonDomain
import BisonTestSupport
import Foundation
import MCPWire
import SuiteTestSupport
import Testing

@testable import BisonMCP

// `find` used to read up to `limit` documents (500 × 16 MB) before shaping trimmed the result to 1 MB; aggregate
// already stopped reading at the byte budget. Both now do.

/// 26 Int64 fields: about 300 BSON bytes, but less text, so the read budget binds before the text budget.
private func wide(_ id: Int) -> BSONDocument {
    (try? BSONDocument([("_id", .int32(Int32(id)))] + (0..<26).map { (String(UnicodeScalar(97 + $0)!), .int64(0)) }))
        ?? [:]
}

@Test("find reads no more than the result byte budget, then pages on from where it stopped", .spec("MCP-32"))
func findStopsAtTheByteBudget() async throws {
    let fixture = try Fixture(documents: [Seed.orders: (0..<12).map(wide)])
    fixture.directory.update { $0.caps = ResultCaps(maxBytes: 1_024, maxCharacters: 1_000_000) }
    let orders: [String: JSONValue] = [
        "connection": "c_read", "database": "shop", "collection": "orders", "sort": ["_id": 1], "limit": 10,
    ]
    let first = await fixture.call("find", orders)
    #expect(!first.isError, "\(first.text)")
    #expect(fixture.connector.calls.finds.last?.maxBytes == 1_024)
    let read = Int(try #require(first["returned"]?.intValue))
    #expect(read * wide(0).byteCount >= 1_024 && read < 10)  // stopped at the budget, not at the limit
    #expect(first["truncated"] == true)
    let cursor = try #require(first["next_cursor"]?.stringValue)
    let next = await fixture.call("get_more", ["next_cursor": .string(cursor)])
    #expect(next["documents"]?.arrayValue?.first?["_id"] == .int(Int64(read)))
    #expect(fixture.connector.calls.finds.last?.maxBytes == 1_024)
}

@Test("a find whose documents all fit the byte budget isn't marked truncated", .spec("MCP-32"))
func findWithinTheByteBudget() async throws {
    let fixture = try Fixture(documents: [Seed.orders: (0..<3).map(wide)])
    let result = await fixture.call("find", ["connection": "c_read", "database": "shop", "collection": "orders"])
    #expect(result["returned"] == 3)
    #expect(result["truncated"] == false)
    #expect(result["next_cursor"] == .null)
}
