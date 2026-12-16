import BSONCore
import BisonDomain
import BisonFeatures
import BisonTestSupport
import Foundation
import SuiteTestSupport
import Testing

@Test("Count counts the applied query under its collation, as the results were found", .spec("DOC-05"))
func countUsesTheQueryCollation() async throws {
    let names = MongoNamespace(database: "qa_shop", collection: "names")
    let connector = ScriptedDatabaseConnector(
        catalog: ["qa_shop": [CollectionInfo(name: "names")]],
        documents: [names: ["a", "A", "b"].map { ["name": .string($0)] }])
    let client = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let model = DocumentsModel(namespace: names, client: client)
    model.draft = QueryDraft(filter: "{ name: 'a' }", collation: "{ locale: 'en', strength: 2 }")
    await model.run()
    #expect(model.lastPage?.documents.count == 2)
    await model.count()
    #expect(model.matchCount.value == 2)
    #expect(connector.calls.countCollations.last == ["locale": "en", "strength": 2])

    model.draft = QueryDraft(filter: "{ name: 'a' }")
    await model.run()
    await model.count()
    #expect(model.matchCount.value == 1)
    #expect(connector.calls.countCollations.last == .some(nil))
}
