import Foundation
import SuiteTestSupport
import Testing

@testable import BisonDomain

private let connection = UUID()
private let users = MongoNamespace(database: "app", collection: "users")

private func find(_ filter: String, projection: String = "", sort: String = "", limit: String = "")
    -> QueryHistoryEntry
{
    .find(connectionID: connection, namespace: users, filter: filter, projection: projection, sort: sort, limit: limit)
}

@Test("formatting differences don't change the fingerprint", .spec("QRY-04"))
func fingerprintIgnoresFormatting() {
    #expect(find(#"{age: {$gt: 21}}"#).fingerprint == find("{ age : {\n  $gt : 21 } }").fingerprint)
    #expect(find("{}").fingerprint == find("").fingerprint)
    #expect(find("", projection: "{ }").fingerprint == find("").fingerprint)
    #expect(find("{a: 1}", limit: " 10 ").fingerprint == find("{a:1}", limit: "10").fingerprint)
}

@Test("different queries have different fingerprints", .spec("QRY-04"))
func fingerprintDistinguishesQueries() {
    #expect(find("{a: 1}").fingerprint != find("{a: 2}").fingerprint)
    #expect(find(#"{name: "a b"}"#).fingerprint != find(#"{name: "ab"}"#).fingerprint)
    #expect(find("{a: 1}").fingerprint != find("", projection: "{a: 1}").fingerprint)
    #expect(find("{}", sort: "{a: 1}").fingerprint != find("{}", sort: "{a: -1}").fingerprint)
    // Words stay separated: `new Date` is not `newDate`.
    #expect(find("{d: new Date(1)}").fingerprint != find("{d: newDate(1)}").fingerprint)
    let aggregate = QueryHistoryEntry.aggregate(connectionID: connection, namespace: users, pipeline: "{a: 1}")
    #expect(aggregate.fingerprint != find("{a: 1}").fingerprint)
    #expect(aggregate.kind == .aggregate)
}

@Test("text inside string literals is kept exactly, including escaped quotes", .spec("QRY-04"))
func normalizationKeepsStrings() {
    #expect(QueryHistoryEntry.normalized(#"{ name : "  two  spaces " }"#) == #"{name:"  two  spaces "}"#)
    #expect(QueryHistoryEntry.normalized(#"{ s : 'it\' s' , t: `x  y` }"#) == #"{s:'it\' s',t:`x  y`}"#)
    #expect(QueryHistoryEntry.normalized(#"{ s: "a\\" , b: 1 }"#) == #"{s:"a\\",b:1}"#)
    #expect(QueryHistoryEntry.normalized("  [ ]  ") == "")
    #expect(QueryHistoryEntry.normalized("[ {$match: {}} ]") == "[{$match:{}}]")
}

@Test("the find factory keeps every field as typed")
func findFactoryKeepsFields() {
    let when = Date(timeIntervalSince1970: 1_000)
    let entry = QueryHistoryEntry.find(
        connectionID: connection, namespace: users, filter: " {a:1} ", projection: "{b: 1}", sort: "{c: -1}",
        collation: "{locale: 'fr'}", limit: "5", skip: "10", executedAt: when, duration: .milliseconds(12),
        resultCount: 3)
    #expect(entry.filter == " {a:1} ")
    #expect(
        [entry.projection, entry.sort, entry.collation, entry.limit, entry.skip]
            == ["{b: 1}", "{c: -1}", "{locale: 'fr'}", "5", "10"])
    #expect(entry.pipeline.isEmpty)
    #expect(entry.kind == .find && entry.executedAt == when && entry.duration == .milliseconds(12))
    #expect(entry.resultCount == 3 && !entry.isPinned)
}
