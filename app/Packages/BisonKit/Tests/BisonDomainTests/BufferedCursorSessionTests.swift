import BSONCore
import BisonDomain
import Foundation
import SuiteCore
import SuiteTestSupport
import Testing

private let users = MongoNamespace(database: "qa_shop", collection: "users")

@Test("the buffered session refuses a pipeline collation it can't apply instead of dropping it", .spec("QRY-10"))
func bufferedSessionRefusesPipelineCollation() async throws {
    let client = try await InMemoryDatabaseConnector().connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let session = BufferedCursorSession(client: client)
    let caseInsensitive: BSONDocument = ["locale": "en", "strength": 2]
    // Read without the collation, "PRO" would match nothing instead of the 30 "pro" users.
    await #expect(throws: Problem.self) {
        _ = try await session.open(
            .aggregate([["$match": ["plan": "PRO"]]], collation: caseInsensitive), in: users, maxTimeMS: 1_000)
    }
    // Without one, a pipeline reads as before; a find's collation is the client's to apply.
    let plain = try await session.open(.aggregate([["$match": ["plan": "pro"]]]), in: users, maxTimeMS: 1_000)
    #expect(try await session.next(plain, max: 100).documents.count == 30)
    let found = try await session.open(
        .find(FindQuery(filter: ["plan": "PRO"], collation: caseInsensitive, limit: 0)), in: users, maxTimeMS: 1_000)
    #expect(try await session.next(found, max: 100).documents.count == 30)
    await session.finish()
}
