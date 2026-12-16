import BSONCore
import BisonDomain
import BisonDriver
import BisonFeatures
import BisonTestSupport
import Foundation
import SuiteTestSupport
import Testing

private let ns = MongoNamespace(database: "qa_shop", collection: "orders")

@Test("switching to raw Extended JSON and back changes no types, so nothing is written", .spec("EDT-02"))
func rawModeKeepsIntegerWidths() async throws {
    let original: BSONDocument = [
        "_id": 1, "big": .int64(5), "small": .int32(5), "real": .double(5),
        "nested": ["count": .int64(7), "list": .array(BSONDocument(array: [.int64(1), .int32(2)]))],
    ]
    let client = try await ScriptedDatabaseConnector().connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let editor = DocumentEditorModel(
        namespace: ns, mode: .edit(original: original), document: original, client: client,
        gate: WriteGate(connection: ConnectionSafetyFlags()))
    #expect(editor.setRawMode(true))
    #expect(editor.setRawMode(false))
    #expect(try editor.pendingUpdate().get() == nil)
    #expect(try editor.currentDocument().get() == original)
    #expect(editor.setRawMode(true))
    #expect(try editor.currentDocument().get() == original)  // saving straight from raw mode too
}

@Test("integer widths follow the original at the same path; new or changed-type values are left alone")
func integerWidthRestoration() throws {
    let original: BSONDocument = ["a": .int64(1), "b": ["c": .int64(2)], "d": .int64(3)]
    let edited: BSONDocument = ["a": .int32(10), "b": ["c": .int32(2)], "d": "text", "e": .int32(4)]
    let restored = IntegerWidths.restoring(edited, like: original)
    #expect(restored == ["a": .int64(10), "b": ["c": .int64(2)], "d": "text", "e": .int32(4)])
}

@Test("TSV copies defuse spreadsheet formulas in cells and headers", .spec("DOC-06"))
func tsvDefusesFormulas() throws {
    let document = try BSONDocument([("_id", .int32(1)), ("=cmd", .string("=HYPERLINK(\"x\")")), ("n", .int64(-5))])
    let tsv = DocumentCopyFormat.tsv.render([document])
    #expect(tsv == "_id\t'=cmd\tn\n1\t'=HYPERLINK(\"x\")\tNumberLong(\"-5\")")
}
