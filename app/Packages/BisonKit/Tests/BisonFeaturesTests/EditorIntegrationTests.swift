import BSONCore
import BisonDomain
import BisonDriver
import Foundation
import MongoCore
import MongoTestSupport
import SuiteCore
import SuiteTestSupport
import Testing

@testable import BisonFeatures

/// The document editor's writes against a real server: the guards MongoDB must accept and evaluate the way the
/// editor expects (EDT-01…03).
@Suite(.integrationOnly, .serialized)
struct EditorIntegrationTests {
    /// Runs `body` with a live client on a fresh database, dropped afterwards.
    private func withCollection(
        _ documents: [BSONDocument],
        _ body: (any DatabaseClient, MongoNamespace) async throws -> Void
    ) async throws {
        let cluster = try await TestCluster.shared()
        let client = try await LiveDatabaseConnector().connect(to: ConnectionProfile(name: "Test", uri: cluster.uri))
        let database = TestCluster.uniqueDatabaseName()
        let namespace = MongoNamespace(database: database, collection: "people")
        let setup = try await MongoPool.open(uri: cluster.uri)
        func cleanUp() async {
            _ = try? await setup.command(["dropDatabase": 1], database: database)
            await client.close()
        }
        do {
            _ = try await client.insert(documents, into: namespace)
            try await body(client, namespace)
        } catch {
            await cleanUp()
            throw error
        }
        await cleanUp()
    }

    private func stored(_ client: any DatabaseClient, _ namespace: MongoNamespace) async throws -> BSONDocument? {
        try await client.find(FindQuery(filter: ["_id": 1], limit: 1), in: namespace).documents.first
    }

    private func openEditor(
        _ client: any DatabaseClient, _ namespace: MongoNamespace, projection: String = ""
    ) async throws -> DocumentEditorModel {
        let model = DocumentsModel(
            namespace: namespace, client: client, draft: QueryDraft(projection: projection), clock: TestClock())
        await model.run()
        model.edit(row: 0)
        let editor = try #require(model.editor)
        await editor.loadIfNeeded()
        return editor
    }

    /// A document from ordered fields whose names aren't literals.
    private func fields(_ elements: [(String, BSONValue)]) throws -> BSONDocument { try BSONDocument(elements) }

    private func node(_ editor: DocumentEditorModel, _ key: String) throws -> EditableDocument.NodeID {
        try #require(editor.document.children(of: nil).first { editor.document[$0]?.key == key })
    }

    @Test(
        "a replace can't revert a field another client changed meanwhile, and saves once reloaded",
        .spec("EDT-03"), .tags(.integration))
    func replaceIsGuardedByTheWholeDocument() async throws {
        let original: BSONDocument = ["_id": 1, "name": "Ann", "ref": "$name", "plan": "pro"]
        try await withCollection([original]) { client, namespace in
            let editor = try await openEditor(client, namespace)
            let moved = try editor.document.moveDown(try node(editor, "name"))  // a reorder is saved as a replace
            #expect(moved)
            _ = try await client.update(["_id": 1], with: ["$set": ["plan": "free"]], in: namespace, multi: false)
            #expect(!(await editor.save()))
            #expect(editor.conflict != nil)
            #expect(try await stored(client, namespace) == ["_id": 1, "name": "Ann", "ref": "$name", "plan": "free"])

            let fresh = try #require(editor.reloadFromServer())
            let movedAgain = try fresh.document.moveDown(try node(fresh, "name"))
            #expect(movedAgain)
            #expect(await fresh.save())
            #expect(try await stored(client, namespace) == ["_id": 1, "ref": "$name", "name": "Ann", "plan": "free"])
        }
    }

    @Test(
        "the whole-document guard works with values the server compares specially",
        .spec("EDT-03"), .tags(.integration))
    func replaceGuardWithUnusualValues() async throws {
        let original = try fields([
            ("_id", 1), ("u", .undefined), ("r", .regex(BSONRegex(pattern: "^a", options: "i"))), ("lo", .minKey),
            ("n", .null), ("nested", obj(["$d": 1, "s": "$x"])), ("tail", "t"),
        ])
        try await withCollection([original]) { client, namespace in
            let editor = try await openEditor(client, namespace)
            let moved = try editor.document.moveDown(try node(editor, "u"))  // a reorder: saved as a replace
            #expect(moved)
            #expect(await editor.save())
            #expect(try await stored(client, namespace)?.keys == ["_id", "r", "u", "lo", "n", "nested", "tail"])

            let again = try await openEditor(client, namespace)
            let movedAgain = try again.document.moveDown(try node(again, "u"))
            #expect(movedAgain)
            _ = try await client.update(["_id": 1], with: ["$set": ["tail": "changed"]], in: namespace, multi: false)
            #expect(!(await again.save()))
            #expect(again.conflict != nil)
            #expect(try await stored(client, namespace)?["tail"] == "changed")
        }
    }

    private func obj(_ document: BSONDocument) -> BSONValue { .document(document) }

    @Test(
        "a 9 MB document saved as a replace fits the server's limit (guarded by its changed fields)",
        .spec("EDT-03"), .tags(.integration))
    func largeReplace() async throws {
        let blob = String(repeating: "x", count: 9 * 1_048_576)
        let original: BSONDocument = ["_id": 1, "name": "Ann", "blob": .string(blob), "plan": "pro"]
        try await withCollection([original]) { client, namespace in
            let editor = try await openEditor(client, namespace)
            let moved = try editor.document.moveDown(try node(editor, "name"))
            #expect(moved)
            #expect(await editor.save())
            #expect(try await stored(client, namespace)?.keys == ["_id", "blob", "name", "plan"])
        }
    }

    @Test(
        "a row read with a projection is saved as the whole document, hidden fields included",
        .spec("EDT-01", "EDT-03"), .tags(.integration))
    func projectedRowKeepsHiddenFields() async throws {
        let original: BSONDocument = [
            "_id": 1, "name": "Ann", "email": "ann@example.com", "big": .int64(9_007_199_254_740_993),
            "at": .date(1_727_526_300_123),
        ]
        try await withCollection([original]) { client, namespace in
            let editor = try await openEditor(client, namespace, projection: "{ name: 1 }")
            #expect(editor.document.document == original)
            editor.setPendingKey("fullName", for: try node(editor, "name"))  // not last: saved as a replace
            #expect(await editor.save())
            #expect(
                try await stored(client, namespace) == [
                    "_id": 1, "fullName": "Ann", "email": "ann@example.com", "big": .int64(9_007_199_254_740_993),
                    "at": .date(1_727_526_300_123),
                ])
        }
    }

    @Test(
        "renaming a field to another Unicode normalization renames it and keeps the document",
        .spec("EDT-03"), .tags(.integration))
    func normalizationRename() async throws {
        let composed = "Caf\u{E9}"
        let decomposed = "Cafe\u{301}"
        let original = try fields([("_id", 1), ("a", 1), (composed, 2)])
        try await withCollection([original]) { client, namespace in
            let editor = try await openEditor(client, namespace)
            #expect(editor.setRawMode(true))
            editor.rawText = editor.rawText.replacingOccurrences(of: composed, with: decomposed, options: .literal)
            #expect(editor.hasChanges)
            #expect(await editor.save())
            let saved = try #require(try await stored(client, namespace))
            #expect(saved == (try fields([("_id", 1), ("a", 1), (decomposed, 2)])))
            #expect(saved.keys.map { Array($0.utf8) } == [Array("_id".utf8), Array("a".utf8), Array(decomposed.utf8)])
        }
    }

    @Test(
        "fields that were undefined or null are guarded by type, which the server accepts",
        .spec("EDT-03"), .tags(.integration))
    func undefinedAndNullGuards() async throws {
        let original = try fields([("_id", 1), ("u", .undefined), ("n", .null), ("k", 1)])
        try await withCollection([original]) { client, namespace in
            // Why the guard matches by type: the server refuses to compare with undefined.
            await #expect(throws: (any Error).self) {
                _ = try await client.update(
                    fields([("_id", 1), ("u", .undefined)]), with: ["$set": ["k": 2]], in: namespace, multi: false)
            }
            let editor = try await openEditor(client, namespace)
            try editor.document.setValue("x", for: try node(editor, "u"))
            try editor.document.setValue("y", for: try node(editor, "n"))
            #expect(await editor.save())
            #expect(
                try await stored(client, namespace)
                    == (try fields([("_id", 1), ("u", "x"), ("n", "y"), ("k", 1)])))

            // A null someone removed meanwhile is a conflict, not a match.
            _ = try await client.update(["_id": 1], with: ["$set": ["n": .null]], in: namespace, multi: false)
            let reread = try await openEditor(client, namespace)
            _ = try await client.update(["_id": 1], with: ["$unset": ["n": ""]], in: namespace, multi: false)
            try reread.document.setValue("z", for: try node(reread, "n"))
            #expect(!(await reread.save()))
            #expect(reread.conflict != nil)
        }
    }

    @Test(
        "an inline edit of a dotted, $-prefixed or empty top-level name changes exactly that field on the server",
        .spec("EDT-03", "EDT-04"), .tags(.integration),
        .enabled(if: TestCluster.serverIsAtLeast(5), "$getField and $unsetField need MongoDB 5.0"))
    func inlineEditsUnaddressableNames() async throws {
        // QA F-M7-1: `$set: { "with.dot": … }` changed the nested `with.dot` and left the top-level field alone.
        let original = try fields([
            ("_id", 1), ("with.dot", "A"), ("with", obj(["dot": "A"])), ("$price", 5), ("", "e"), ("tail", 1),
        ])
        try await withCollection([original]) { client, namespace in
            let model = DocumentsModel(namespace: namespace, client: client, clock: TestClock())
            await model.run()
            let row = try #require(DocumentsModel.rowID(of: original))
            #expect(await model.updateCell(rowID: row, key: "with.dot", text: "B"))
            #expect(await model.updateCell(rowID: row, key: "$price", text: "6"))
            #expect(await model.updateCell(rowID: row, key: "", text: "E"))
            #expect(
                try await stored(client, namespace)
                    == (try fields([
                        ("_id", 1), ("with.dot", "B"), ("with", obj(["dot": "A"])), ("$price", 6), ("", "E"),
                        ("tail", 1),
                    ])))

            // Guarded by name: a concurrent change of the field makes the edit a conflict, and nothing is written.
            let stale = try #require(model.document(withRowID: row))
            _ = try await client.update(
                ["_id": 1],
                pipeline: [
                    [
                        "$replaceWith": [
                            "$setField": ["field": ["$literal": "with.dot"], "input": "$$ROOT", "value": "server"]
                        ]
                    ]
                ],
                in: namespace, maxTimeMS: 0)
            #expect(model.document(withRowID: row) == stale)
            #expect(!(await model.updateCell(rowID: row, key: "with.dot", text: "mine")))
            #expect(model.gate.problem?.title == "The document changed on the server")
            #expect(try await stored(client, namespace)?["with.dot"] == "server")
        }
    }

    @Test(
        "a field written by name leaves every other field's bytes as they were, whatever its type",
        .spec("EDT-03"), .tags(.integration),
        .enabled(if: TestCluster.serverIsAtLeast(5), "$getField and $unsetField need MongoDB 5.0"))
    func fieldWritesKeepOtherBytes() async throws {
        // QA review D2: `$replaceWith: { $mergeObjects: ["$$ROOT", …] }` has the server rebuild the whole document
        // through the aggregation engine; every untouched field must come back byte for byte.
        let original = try ExtendedJSON.document(
            from: #"""
                {"_id": 1, "$price": 5,
                 "undefined": {"$undefined": true},
                 "pointer": {"$dbPointer": {"$ref": "db.c", "$id": {"$oid": "5f0000000000000000000001"}}},
                 "symbol": {"$symbol": "s"},
                 "scoped": {"$code": "function () { return x }", "$scope": {"x": 1}},
                 "code": {"$code": "function () {}"},
                 "oldBinary": {"$binary": {"base64": "AAAAAQI=", "subType": "02"}},
                 "uuid": {"$binary": {"base64": "ESIzRFVmd4iZqrvM3e7/AA==", "subType": "04"}},
                 "negativeZero": {"$numberDouble": "-0.0"},
                 "nan": {"$numberDouble": "NaN"},
                 "decimal": {"$numberDecimal": "1.10"},
                 "int64": {"$numberLong": "-9223372036854775808"},
                 "int32": 7,
                 "whole": {"$numberDouble": "5.0"},
                 "regex": {"$regularExpression": {"pattern": "^a.b$", "options": "imsx"}},
                 "date": {"$date": {"$numberLong": "-1"}},
                 "timestamp": {"$timestamp": {"t": 1, "i": 2}},
                 "min": {"$minKey": 1}, "max": {"$maxKey": 1},
                 "duplicates": {"a": 1, "a": 2},
                 "nested": {"$inner": {"with.dot": [1, {"$numberLong": "2"}, null]}},
                 "tail": "end"}
                """#)
        try await withCollection([original]) { client, namespace in
            let stored0 = try #require(try await stored(client, namespace))
            let edited = try BSONDocument(stored0.map { ($0.key, $0.key == "$price" ? BSONValue.int32(6) : $0.value) })
            let update = try #require(try DocumentDiff.update(from: stored0, to: edited))
            #expect(update.writesFields)
            let filter = update.conflictGuard(for: stored0)
            let write = update.write(replacingWith: edited)
            guard case .pipeline = write else {
                Issue.record("expected a field pipeline, got \(write)")
                return
            }
            let result = try await write.perform(on: client, filter: filter, in: namespace, maxTimeMS: 0)
            #expect(result.matched == 1)
            let after = try #require(try await stored(client, namespace))
            #expect(after.keys == stored0.keys)
            for element in stored0 where element.key != "$price" {
                #expect(
                    after.first { $0.key == element.key }?.value == element.value, "\(element.key) changed")
            }
            #expect(after["$price"] == .int32(6))
            #expect(
                Array(ExtendedJSON.string(after, mode: .canonical).utf8)
                    == Array(ExtendedJSON.string(edited, mode: .canonical).utf8))
        }
    }

    @Test(
        "the editor saves a document with $-prefixed and empty names, by name or as a pipeline replacement",
        .spec("EDT-01", "EDT-03"), .tags(.integration),
        .enabled(if: TestCluster.serverIsAtLeast(5), "$getField and $unsetField need MongoDB 5.0"))
    func editorSavesUnaddressableNames() async throws {
        let original = try fields([("_id", 1), ("", "e"), ("$price", 5), ("a.b", 1), ("plain", 1)])
        try await withCollection([original]) { client, namespace in
            let editor = try await openEditor(client, namespace)
            #expect(editor.document.isValid)
            try editor.document.setValue(6, for: try node(editor, "$price"))
            try editor.document.delete(try node(editor, "a.b"))
            _ = try editor.document.addField(named: "$new", value: "n")
            #expect(await editor.save())
            #expect(
                try await stored(client, namespace)
                    == (try fields([("_id", 1), ("", "e"), ("$price", 6), ("plain", 1), ("$new", "n")])))

            // A reorder is a replacement; with "$price" at the top level it goes as `$replaceWith: { $literal }`.
            let again = try await openEditor(client, namespace)
            #expect(try again.document.moveDown(try node(again, "$price")))
            #expect(await again.save())
            #expect(
                try await stored(client, namespace)
                    == (try fields([("_id", 1), ("", "e"), ("plain", 1), ("$price", 6), ("$new", "n")])))
        }
    }

    @Test(
        "rows whose _id the server computed from a projection delete and change nothing", .spec("EDT-05", "EDT-04"),
        .tags(.integration))
    func computedIDRowsChangeNothing() async throws {
        let documents: [BSONDocument] = [["_id": 1, "ref": 2, "name": "one"], ["_id": 2, "name": "two"]]
        try await withCollection(documents) { client, namespace in
            let model = DocumentsModel(
                namespace: namespace, client: client, draft: QueryDraft(projection: "{ _id: '$ref', name: 1 }"),
                clock: TestClock())
            await model.run()
            let row = try #require(model.document(at: 0))
            #expect(row["_id"] == 2, "the server shows document 1 under document 2's _id")
            model.selection = [0]
            await model.deleteSelected()
            #expect(model.gate.pending == nil && model.gate.problem != nil)
            let rowID = try #require(DocumentsModel.rowID(of: row))
            #expect(!(await model.updateCell(rowID: rowID, key: "name", text: "changed")))
            let stored = try await client.find(FindQuery(sort: ["_id": 1]), in: namespace).documents
            #expect(stored == documents)
        }
    }

    @Test(
        "a field shaped like an Extended JSON wrapper keeps the document in the tree, and saving leaves it alone",
        .spec("EDT-02"), .tags(.integration),
        .enabled(if: TestCluster.serverIsAtLeast(5), "$-prefixed names in subdocuments need MongoDB 5.0"))
    func wrapperShapedFieldsStayExact() async throws {
        let original = try fields([
            ("_id", 1), ("meta", .document(try fields([("$oid", "5f0000000000000000000000")]))), ("name", "Ann"),
        ])
        try await withCollection([original]) { client, namespace in
            let editor = try await openEditor(client, namespace)
            #expect(!editor.setRawMode(true))
            try editor.document.setValue("Bea", for: try node(editor, "name"))
            #expect(await editor.save())
            let saved = try #require(try await stored(client, namespace))
            #expect(saved["meta"] == original["meta"], "still an object with a $oid field, not an ObjectId")
            #expect(saved["name"] == "Bea")
        }
    }
}
