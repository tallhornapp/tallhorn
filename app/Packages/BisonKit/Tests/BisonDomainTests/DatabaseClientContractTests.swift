import BSONCore
import BisonDomain
import BisonTestSupport
import Foundation
import SuiteCore
import SuiteTestSupport
import Testing

// The in-memory client keeps the live client's rules, so editor, script and agent tests see what a real server
// would do.

private let people = MongoNamespace(database: "db", collection: "people")

private func client(_ documents: [BSONDocument]) async throws -> any DatabaseClient {
    try await InMemoryDatabaseConnector(
        catalog: ["db": [CollectionInfo(name: "people")]], documents: [people: documents]
    )
    .connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
}

// MARK: - Updates and replacements (C4)

@Test(
    "an update without operators is refused instead of replacing the document", .spec("EDT-03", "QRY-10"),
    arguments: [
        [:], ["plan": "pro"], ["$set": ["plan": "pro"], "name": "Zed"],
    ] as [BSONDocument])
func updateNeedsOperators(update: BSONDocument) async throws {
    let original: BSONDocument = ["_id": 1, "name": "Ann", "plan": "free"]
    let client = try await client([original])
    let error = await #expect(throws: Problem.self) {
        _ = try await client.update(["_id": 1], with: update, in: people, multi: false)
    }
    #expect(error == (update.isEmpty ? WriteDocumentRules.emptyUpdate : WriteDocumentRules.updateWithoutOperators))
    #expect(try await client.find(FindQuery(), in: people).documents == [original])
}

@Test("a replacement with update operators is refused instead of running as an update", .spec("EDT-05", "QRY-10"))
func replacementWithoutOperators() async throws {
    let original: BSONDocument = ["_id": 1, "name": "Ann"]
    let client = try await client([original])
    for replacement: BSONDocument in [["$set": ["name": "Zed"]], ["name": "Zed", "$unset": ["x": ""]]] {
        await #expect(throws: WriteDocumentRules.replacementWithOperators) {
            _ = try await client.replace(["_id": 1], with: replacement, in: people)
        }
    }
    #expect(try await client.find(FindQuery(), in: people).documents == [original])
    #expect(try await client.replace(["_id": 1], with: ["name": "Zed"], in: people).modified == 1)
    #expect(try await client.replace(["_id": 1], with: [:], in: people).modified == 1)
    #expect(
        try await client.update(["_id": 1], with: ["$set": ["name": "Ann"]], in: people, multi: false).modified == 1)
}

@Test("the write rules name what's wrong and how to fix it")
func writeRuleProblems() {
    for problem in [
        WriteDocumentRules.emptyUpdate, WriteDocumentRules.updateWithoutOperators,
        WriteDocumentRules.replacementWithOperators,
    ] {
        #expect(!problem.title.isEmpty && !problem.message.isEmpty)
    }
    #expect(throws: Never.self) { try WriteDocumentRules.checkUpdate(["$set": ["a": 1], "$inc": ["n": 1]]) }
    #expect(throws: Never.self) { try WriteDocumentRules.checkReplacement(["a": ["$set": 1]]) }  // nested is data
}

// MARK: - Collation (L18)

@Test("count and find compare strings under the query's collation", .spec("DOC-05"))
func collationCounts() async throws {
    let client = try await client(
        ["a", "A", "á", "b"].enumerated().map { ["_id": .int32(Int32($0)), "name": .string($1)] })
    let caseInsensitive: BSONDocument = ["locale": "en", "strength": 2]
    let baseLetters: BSONDocument = ["locale": "en", "strength": 1]
    #expect(try await client.count(["name": "a"], in: people, maxTimeMS: 1_000) == 1)
    #expect(try await client.count(["name": "a"], in: people, collation: caseInsensitive, maxTimeMS: 1_000) == 2)
    #expect(try await client.count(["name": "a"], in: people, collation: baseLetters, maxTimeMS: 1_000) == 3)
    #expect(try await client.count(["name": "a"], in: people, collation: ["locale": "en"], maxTimeMS: 1_000) == 1)
    #expect(try await client.count(["name": "a"], in: people, collation: ["locale": "simple"], maxTimeMS: 1_000) == 1)
    #expect(
        try await client.count(
            ["name": ["$in": .array(BSONDocument(array: ["B"]))]], in: people, collation: caseInsensitive,
            maxTimeMS: 1_000) == 1)
    #expect(
        try await client.count(["name": ["$gt": "A"]], in: people, collation: caseInsensitive, maxTimeMS: 1_000) == 2)
    let page = try await client.find(FindQuery(filter: ["name": "A"], collation: caseInsensitive), in: people)
    #expect(page.documents.map { $0["_id"] } == [.int32(0), .int32(1)])
}

@Test("a read-only connection passes the collation through", .spec("CONN-17", "DOC-05"))
func readOnlyCountCollation() async throws {
    let connector = ScriptedDatabaseConnector()
    let base = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let collation: BSONDocument = ["locale": "fr", "strength": 2]
    let users = MongoNamespace(database: "qa_shop", collection: "users")
    _ = try await ReadOnlyDatabaseClient(base).count(["a": 1], in: users, collation: collation, maxTimeMS: 1_000)
    #expect(connector.calls.counts == [["a": 1]])
    #expect(connector.calls.countCollations == [collation])
}

// MARK: - Byte budget (M5)

@Test("find stops reading at its byte budget and keeps the document that reaches it", .spec("MCP-32"))
func findByteBudget() async throws {
    let documents: [BSONDocument] = (0..<10).map { ["_id": .int32(Int32($0)), "pad": .string("x")] }
    let size = documents[0].byteCount
    let client = try await client(documents)
    let budgeted = try await client.find(FindQuery(limit: 8, maxBytes: size * 3), in: people)
    #expect(budgeted.documents.map { $0["_id"] } == [.int32(0), .int32(1), .int32(2)])
    #expect(budgeted.hasMore)
    let crossing = try await client.find(FindQuery(limit: 8, maxBytes: size * 3 + 1), in: people)
    #expect(crossing.documents.count == 4)
    let last = try await client.find(FindQuery(skip: 8, limit: 8, maxBytes: size * 100), in: people)
    #expect(last.documents.count == 2 && !last.hasMore)
    let unbudgeted = try await client.find(FindQuery(limit: 8), in: people)
    #expect(unbudgeted.documents.count == 8 && unbudgeted.hasMore)
    // No budget at all, as the live driver reads it.
    #expect(try await client.find(FindQuery(limit: 8, maxBytes: 0), in: people).documents.count == 8)
}
