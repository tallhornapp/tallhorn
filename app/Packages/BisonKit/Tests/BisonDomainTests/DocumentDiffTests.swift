import BSONCore
import SuiteCore
import SuiteTestSupport
import Testing

@testable import BisonDomain

private func diff(_ original: BSONDocument, _ edited: BSONDocument) throws -> DocumentUpdate {
    try #require(try DocumentDiff.update(from: original, to: edited))
}

private func paths(_ update: DocumentUpdate) -> [String] { update.set.map(\.path) }

@Test("identical documents produce no update", .spec("EDT-03"))
func diffNoChange() throws {
    let doc: BSONDocument = ["_id": 1, "a": obj(["b": arr(1, 2)])]
    #expect(try DocumentDiff.update(from: doc, to: doc) == nil)
}

@Test("a changed scalar sets only that field", .spec("EDT-03"))
func diffScalar() throws {
    let update = try diff(["_id": 1, "a": 1, "b": "x"], ["_id": 1, "a": 1, "b": "y"])
    #expect(paths(update) == ["b"])
    #expect(update.unset.isEmpty)
    #expect(!update.requiresReplace)
    #expect(update.updateDocument == ["$set": obj(["b": "y"])])
    #expect(update.changes == [DiffLine(path: "b", kind: .changed, oldValue: "\"x\"", newValue: "\"y\"")])
}

@Test("int64 and type changes stay exact", .spec("EDT-03", "EDT-08"))
func diffExactTypes() throws {
    let update = try diff(
        ["_id": 1, "n": .int64(9_007_199_254_740_992), "i": 1],
        ["_id": 1, "n": .int64(9_007_199_254_740_993), "i": 1.0])
    #expect(paths(update) == ["n", "i"])
    #expect(update.set[0].value == .int64(9_007_199_254_740_993))
    #expect(update.set[1].value == .double(1))
    #expect(update.changes[0].newValue == "NumberLong(\"9007199254740993\")")
    #expect(update.changes[1].newValue == "Double(1)")
}

@Test("nested changes use dotted paths", .spec("EDT-03"))
func diffNested() throws {
    let update = try diff(
        ["_id": 1, "addr": obj(["city": "A", "zip": "1", "geo": obj(["lat": 1])])],
        ["_id": 1, "addr": obj(["city": "B", "zip": "1", "geo": obj(["lat": 2])])])
    #expect(paths(update) == ["addr.city", "addr.geo.lat"])
}

@Test("equal-length arrays recurse by index; other lengths set the whole array", .spec("EDT-03"))
func diffArrays() throws {
    let items = arr(obj(["qty": 1]), obj(["qty": 2]), obj(["qty": 3]))
    let same = try diff(
        ["_id": 1, "items": items], ["_id": 1, "items": arr(obj(["qty": 1]), obj(["qty": 2]), obj(["qty": 5]))])
    #expect(paths(same) == ["items.2.qty"])
    #expect(same.updateDocument == ["$set": obj(["items.2.qty": 5])])

    let longer = try diff(["_id": 1, "items": arr(1, 2)], ["_id": 1, "items": arr(1, 2, 3)])
    #expect(paths(longer) == ["items"])
    #expect(longer.set[0].value == arr(1, 2, 3))

    let scalars = try diff(["_id": 1, "t": arr("a", "b")], ["_id": 1, "t": arr("a", "c")])
    #expect(paths(scalars) == ["t.1"])
}

@Test("removed fields are unset and added fields are appended", .spec("EDT-03"))
func diffAddRemove() throws {
    let update = try diff(["_id": 1, "a": 1, "b": 2], ["_id": 1, "b": 2, "c": 3, "d": obj(["x": 1])])
    #expect(paths(update) == ["c", "d"])
    #expect(update.unset == ["a"])
    #expect(update.updateDocument == ["$set": obj(["c": 3, "d": obj(["x": 1])]), "$unset": obj(["a": ""])])
    #expect(update.changes.map(\.kind) == [.added, .added, .removed])
    #expect(update.changes.last == DiffLine(path: "a", kind: .removed, oldValue: "1", newValue: nil))
    #expect(!update.requiresReplace)

    let onlyUnset = try diff(["_id": 1, "a": 1], ["_id": 1])
    #expect(onlyUnset.updateDocument == ["$unset": obj(["a": ""])])
}

@Test("a sub-document whose keys were reordered or inserted mid-way is set whole", .spec("EDT-03"))
func diffSubdocumentOrder() throws {
    let reordered = try diff(["_id": 1, "m": obj(["a": 1, "b": 2])], ["_id": 1, "m": obj(["b": 2, "a": 1])])
    #expect(paths(reordered) == ["m"])
    #expect(!reordered.requiresReplace)

    let insertedMidway = try diff(
        ["_id": 1, "m": obj(["a": 1, "c": 3])], ["_id": 1, "m": obj(["a": 1, "b": 2, "c": 3])])
    #expect(paths(insertedMidway) == ["m"])

    let appended = try diff(["_id": 1, "m": obj(["a": 1])], ["_id": 1, "m": obj(["a": 1, "b": 2])])
    #expect(paths(appended) == ["m.b"])

    // New keys are appended in MongoDB's field order, so an edit with that order stays minimal.
    let sortedAppend = try diff(["_id": 1, "m": obj(["z": 1])], ["_id": 1, "m": obj(["z": 1, "10": 1, "a": 1])])
    #expect(paths(sortedAppend) == ["m.10", "m.a"])
    let unsortedAppend = try diff(["_id": 1, "m": obj(["z": 1])], ["_id": 1, "m": obj(["z": 1, "a": 1, "10": 1])])
    #expect(paths(unsortedAppend) == ["m"])
}

@Test("a top-level reorder needs a replace", .spec("EDT-03"))
func diffTopLevelReorder() throws {
    let update = try diff(["_id": 1, "a": 1, "b": 2], ["_id": 1, "b": 2, "a": 1])
    #expect(update.requiresReplace)
    #expect(update.set.isEmpty && update.unset.isEmpty)
    #expect(update.changes == [DiffLine(path: "", kind: .reordered, oldValue: "_id, a, b", newValue: "_id, b, a")])
}

@Test("keys with dots or a leading $ fall back to the nearest expressible ancestor", .spec("EDT-03"))
func diffUnexpressibleKeys() throws {
    let nested = try diff(
        ["_id": 1, "meta": obj(["a.b": 1, "ok": 1]), "other": 1],
        ["_id": 1, "meta": obj(["a.b": 2, "ok": 1]), "other": 2])
    #expect(paths(nested) == ["meta", "other"])
    #expect(!nested.requiresReplace && !nested.writesFields)

    let removedNested = try diff(["_id": 1, "meta": obj(["$x": 1, "ok": 1])], ["_id": 1, "meta": obj(["ok": 1])])
    #expect(paths(removedNested) == ["meta"])

    // At the top level there is no ancestor: the changed fields are written whole, by name.
    let topLevel = try diff(["_id": 1, "$x": 1, "a": 1], ["_id": 1, "$x": 2, "a": 2])
    #expect(!topLevel.requiresReplace && topLevel.writesFields)
    #expect(topLevel.fields == [FieldWrite(name: "$x", value: 2), FieldWrite(name: "a", value: 2)])
    #expect(topLevel.set.isEmpty && topLevel.unset.isEmpty)
    #expect(topLevel.changes.contains(DiffLine(path: "$x", kind: .changed, oldValue: "1", newValue: "2")))

    let removedTop = try diff(["_id": 1, "a.b": 1], ["_id": 1])
    #expect(!removedTop.requiresReplace)
    #expect(removedTop.fields == [FieldWrite(name: "a.b", value: nil)])
    #expect(removedTop.changes == [DiffLine(path: "a.b", kind: .removed, oldValue: "1", newValue: nil)])

    let emptyKey = try diff(["_id": 1, "m": obj(["": 1])], ["_id": 1, "m": obj(["": 2])])
    #expect(paths(emptyKey) == ["m"])
}

@Test("an edit to a top-level name with a dot changes that field, never the nested path", .spec("EDT-03", "EDT-04"))
func diffDottedTopLevelName() throws {
    // QA F-M7-1: `{ "with.dot": "A", with: { dot: "A" } }` — a `$set` of "with.dot" would change the nested field.
    let original: BSONDocument = ["_id": 1, "with.dot": "A", "with": obj(["dot": "A"])]
    let edited: BSONDocument = ["_id": 1, "with.dot": "B", "with": obj(["dot": "A"])]
    let update = try diff(original, edited)
    #expect(update.fields == [FieldWrite(name: "with.dot", value: "B")])
    #expect(update.write(replacingWith: edited) == .pipeline(update.updatePipeline))
    let root: BSONValue = "$$ROOT"
    #expect(
        update.updatePipeline == [
            ["$replaceWith": obj(["$mergeObjects": arr(root, obj(["$literal": obj(["with.dot": "B"])]))])]
        ])
    let current = obj(["$getField": obj(["field": obj(["$literal": "with.dot"]), "input": root])])
    #expect(
        update.conflictGuard(for: original) == [
            "_id": 1, "$expr": obj(["$eq": arr(current, obj(["$literal": "A"]))]),
        ])
    #expect(DocumentDiff.apply(update, to: original) == edited)
}

@Test("removed, added and empty-named top-level fields are written by name, in the edited order", .spec("EDT-03"))
func diffFieldWritesOrder() throws {
    let original = try fields([("_id", 1), ("", "e"), ("$price", 1), ("keep", 1), ("gone.x", 1)])
    // New fields in an order MongoDB's `$set` wouldn't produce ("z" before "a"), plus "$new".
    let edited = try fields([("_id", 1), ("", "E"), ("$price", 1), ("keep", 1), ("z", 1), ("a", 2), ("$new", 3)])
    let update = try diff(original, edited)
    #expect(!update.requiresReplace)
    #expect(
        update.fields == [
            FieldWrite(name: "", value: "E"), FieldWrite(name: "z", value: 1), FieldWrite(name: "a", value: 2),
            FieldWrite(name: "$new", value: 3), FieldWrite(name: "gone.x", value: nil),
        ])
    #expect(!update.changes.contains { $0.kind == .reordered })
    let root: BSONValue = "$$ROOT"
    #expect(update.updatePipeline.count == 2)
    #expect(
        update.updatePipeline.last == [
            "$replaceWith": obj(["$unsetField": obj(["field": obj(["$literal": "gone.x"]), "input": root])])
        ])
    #expect(DocumentDiff.apply(update, to: original) == edited)

    // New fields appended in MongoDB's own order with only path-safe names stay a plain `$set`.
    let sorted = try diff(["_id": 1, "k": 1], ["_id": 1, "k": 1, "a": 1, "z": 1])
    #expect(!sorted.writesFields && paths(sorted) == ["a", "z"])
}

@Test(
    "plain names written by name need only MongoDB 4.2: a path guard and an $unset stage", .spec("EDT-03"))
func plainFieldWritesRunOnOlderServers() throws {
    // QA review D1: adding "zip" then "city" went by name with $getField/$unsetField and failed on 4.4.
    let original: BSONDocument = ["_id": 1, "name": "Ann", "old": true]
    let edited: BSONDocument = ["_id": 1, "name": "Ann", "zip": "10115", "city": "Berlin"]
    let update = try diff(original, edited)
    #expect(update.writesFields && !update.needsFieldOperators)
    #expect(update.updatePipeline.last == ["$unset": arr("old")])
    let guarded = update.conflictGuard(for: original)
    #expect(guarded == ["_id": 1, "zip": obj(["$exists": false]), "city": obj(["$exists": false]), "old": true])
    #expect(
        !WriteDocumentRules.usesFieldOperators([
            .document(guarded), .array(BSONDocument(array: update.updatePipeline.map { .document($0) })),
        ]))
    #expect(DocumentDiff.apply(update, to: original) == edited)
    // A name a path can't address still needs the 5.0 operators, for that name only.
    let mixed = try diff(original, ["_id": 1, "name": "Ann", "zip": "1", "a.b": 2])
    #expect(mixed.needsFieldOperators)
    #expect(WriteDocumentRules.usesFieldOperators([.document(mixed.conflictGuard(for: original))]))
}

@Test("fields written by name are guarded by name, with null, undefined and missing compared by type", .spec("EDT-03"))
func fieldWritesGuard() throws {
    let original = try fields([("_id", 1), ("$u", .undefined), ("$n", .null), ("$d", obj(["$x": 1]))])
    let edited = try fields([("_id", 1), ("$u", 1), ("$n", 2), ("$d", 3), ("$new", 4)])
    let update = try diff(original, edited)
    let root: BSONValue = "$$ROOT"
    func current(_ name: String) -> BSONValue {
        obj(["$getField": obj(["field": obj(["$literal": .string(name)]), "input": root])])
    }
    func type(_ name: String, _ type: String) -> BSONValue {
        obj(["$eq": arr(obj(["$type": current(name)]), .string(type))])
    }
    #expect(
        update.conflictGuard(for: original) == [
            "_id": 1,
            "$expr": obj([
                "$and": arr(
                    type("$u", "undefined"), type("$n", "null"),
                    obj(["$eq": arr(current("$d"), obj(["$literal": obj(["$x": 1])]))]), type("$new", "missing"))
            ]),
        ])
}

@Test("a replacement is sent as a pipeline when a top-level name starts with $", .spec("EDT-03"))
func replacementWithDollarNames() throws {
    let original: BSONDocument = ["_id": 1, "$price": 1, "a": 1]
    let edited: BSONDocument = ["_id": 1, "a": 1, "$price": 1]  // reordered: only a replacement reproduces it
    let update = try diff(original, edited)
    #expect(update.requiresReplace && update.replaceReason == .fieldOrder)
    #expect(update.write(replacingWith: edited) == .pipeline([["$replaceWith": obj(["$literal": .document(edited)])]]))
    let plain = try diff(["_id": 1, "a": 1, "b": 1], ["_id": 1, "b": 1, "a": 1])
    #expect(plain.write(replacingWith: ["_id": 1, "b": 1, "a": 1]) == .replace(["_id": 1, "b": 1, "a": 1]))
}

@Test("the in-memory engine runs field pipelines and their guards like MongoDB", .spec("EDT-03"))
func fieldPipelinesInMemory() async throws {
    let client = try await InMemoryDatabaseConnector().connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let namespace = MongoNamespace(database: "qa_scratch", collection: "names")
    let original = try fields([("_id", 1), ("with.dot", "A"), ("with", obj(["dot": "A"])), ("$d", 1), ("", "e")])
    _ = try await client.insert([original], into: namespace)
    let edited = try fields([("_id", 1), ("with.dot", "B"), ("with", obj(["dot": "A"])), ("", "E"), ("$new", 2)])
    let update = try diff(original, edited)
    let guarded = update.conflictGuard(for: original)
    #expect(try await client.update(guarded, pipeline: update.updatePipeline, in: namespace, maxTimeMS: 0).matched == 1)
    let stored = try await client.find(FindQuery(), in: namespace).documents
    #expect(stored == [edited], "\(stored.map { ShellSyntax.render($0) }) vs \(ShellSyntax.render(edited))")
    // The same write again: its guard no longer matches.
    #expect(try await client.update(guarded, pipeline: update.updatePipeline, in: namespace, maxTimeMS: 0).matched == 0)
    // A replacement pipeline keeps `_id` and refuses to change it.
    let replacement = try fields([("$z", 1), ("a", 1)])
    _ = try await client.update(
        ["_id": 1], pipeline: [["$replaceWith": obj(["$literal": .document(replacement)])]],
        in: namespace, maxTimeMS: 0)
    #expect(
        try await client.find(FindQuery(), in: namespace).documents == [try fields([("_id", 1), ("$z", 1), ("a", 1)])])
    await #expect(throws: Problem.self) {
        try await client.update(
            ["_id": 1], pipeline: [["$replaceWith": obj(["$literal": obj(["_id": 2])])]],
            in: namespace, maxTimeMS: 0)
    }
    await #expect(throws: Problem.self) {
        try await client.update(["_id": 1], pipeline: [["$match": obj([:])]], in: namespace, maxTimeMS: 0)
    }
    await #expect(throws: Problem.self) {
        try await client.update(["_id": 1], pipeline: [], in: namespace, maxTimeMS: 0)
    }
}

@Test("duplicate keys can't be addressed by path", .spec("EDT-03"))
func diffDuplicateKeys() throws {
    let original = try BSONDocument([("_id", 1), ("a", 1), ("a", 2)])
    let edited = try BSONDocument([("_id", 1), ("a", 1), ("a", 3)])
    let update = try diff(original, edited)
    #expect(update.requiresReplace && update.replaceReason == .duplicateFields)
    #expect(update.changes.map(\.path) == [""])

    let nestedOriginal: BSONDocument = ["_id": 1, "m": .document(original)]
    let nestedEdited: BSONDocument = ["_id": 1, "m": .document(edited)]
    #expect(paths(try diff(nestedOriginal, nestedEdited)) == ["m"])
}

@Test("changing or removing _id is an error, and a document needs an _id", .spec("EDT-03"))
func diffIdentifier() {
    #expect(throws: DocumentDiffError.identifierChanged) {
        try DocumentDiff.update(from: ["_id": 1, "a": 1], to: ["_id": 2, "a": 1])
    }
    #expect(throws: DocumentDiffError.identifierChanged) {
        try DocumentDiff.update(from: ["_id": 1, "a": 1], to: ["a": 1])
    }
    #expect(throws: DocumentDiffError.identifierChanged) {
        try DocumentDiff.update(from: ["_id": 1], to: ["_id": .int64(1)])
    }
    #expect(throws: DocumentDiffError.missingIdentifier) {
        try DocumentDiff.update(from: ["a": 1], to: ["a": 2])
    }
    for error in [DocumentDiffError.identifierChanged, .missingIdentifier] {
        #expect(!error.message.isEmpty && !error.recoverySuggestion.isEmpty)
    }
}

@Test("the conflict guard matches the original values of every changed path", .spec("EDT-03"))
func conflictGuard() throws {
    let regex = BSONValue.regex(BSONRegex(pattern: "^a", options: "i"))
    let original: BSONDocument = [
        "_id": .objectId(ObjectId(hex: "650000000000000000000001")!), "a": 1, "sub": obj(["x": 1, "y": 2]),
        "r": regex, "items": arr(1, 2),
    ]
    let edited: BSONDocument = [
        "_id": .objectId(ObjectId(hex: "650000000000000000000001")!), "a": 2, "sub": obj(["y": 2, "x": 1]),
        "items": arr(1, 3), "c": true,
    ]
    let update = try diff(original, edited)
    #expect(
        update.conflictGuard(for: original) == [
            "_id": .objectId(ObjectId(hex: "650000000000000000000001")!),
            "a": 1,
            "sub": obj(["$eq": obj(["x": 1, "y": 2])]),
            "items.1": 2,
            "c": obj(["$exists": false]),
            "r": obj(["$eq": regex]),
        ])
}

@Test("apply creates parents, pads arrays and orders new fields like MongoDB", .spec("EDT-03"))
func applySemantics() throws {
    func update(set: [(String, BSONValue)] = [], unset: [String] = []) throws -> DocumentUpdate {
        // Build an update through the diff API by diffing against a document that produces these operations.
        var original: [(String, BSONValue)] = [("_id", 1)]
        var edited: [(String, BSONValue)] = [("_id", 1)]
        for path in unset { original.append((path, 0)) }
        for (path, value) in set {
            edited.append((path, value))
        }
        return try diff(BSONDocument(original), BSONDocument(edited))
    }
    // New top-level fields append in MongoDB order: numeric names numerically, then by bytes.
    let appended = try update(set: [("9", 1), ("10", 1), ("B", 1), ("a", 1)])
    #expect(DocumentDiff.apply(appended, to: ["_id": 1, "z": 0]).keys == ["_id", "z", "9", "10", "B", "a"])

    // A dotted set on a missing parent creates intermediate documents.
    let nested = try diff(["_id": 1, "m": obj(["k": 1])], ["_id": 1, "m": obj(["k": 1, "n": obj(["deep": 1])])])
    #expect(DocumentDiff.apply(nested, to: ["_id": 1]) == ["_id": 1, "m": obj(["n": obj(["deep": 1])])])

    // An index past the end pads with null; unsetting an element leaves null.
    let index = try diff(["_id": 1, "arr": arr(1, 2)], ["_id": 1, "arr": arr(1, 9)])
    #expect(DocumentDiff.apply(index, to: ["_id": 1, "arr": arr(1)]) == ["_id": 1, "arr": arr(1, 9)])
    #expect(DocumentDiff.apply(index, to: ["_id": 1, "arr": arr()]) == ["_id": 1, "arr": arr(.null, 9)])
    let unsetElement = try diff(["_id": 1, "arr": arr(obj(["a": 1]))], ["_id": 1, "arr": arr(obj([:]))])
    #expect(unsetElement.unset == ["arr.0.a"])
    #expect(
        DocumentDiff.apply(unsetElement, to: ["_id": 1, "arr": arr(obj(["a": 1]))]) == ["_id": 1, "arr": arr(obj([:]))])

    // Paths MongoDB would reject are ignored: through a scalar, or a name on an array.
    #expect(DocumentDiff.apply(nested, to: ["_id": 1, "m": 5]) == ["_id": 1, "m": 5])
    #expect(DocumentDiff.apply(nested, to: ["_id": 1, "m": arr(1)]) == ["_id": 1, "m": arr(1)])
    // Unsetting something missing is a no-op, also below a missing parent.
    let removeDeep = try diff(["_id": 1, "m": obj(["k": obj(["x": 1])])], ["_id": 1, "m": obj(["k": obj([:])])])
    #expect(DocumentDiff.apply(removeDeep, to: ["_id": 1]) == ["_id": 1])
    #expect(DocumentDiff.apply(try update(unset: ["gone"]), to: ["_id": 1]) == ["_id": 1])
    // Direct operations: unsetting an existing element leaves null; later operations on a path win.
    let direct = DocumentUpdate(set: [("arr.5", 1), ("x", 1), ("x", 2)], unset: ["arr.0", "arr.9", "m.k"])
    #expect(
        DocumentDiff.apply(direct, to: ["_id": 1, "arr": arr(1, 2), "m": obj(["k": 1, "j": 2])]) == [
            "_id": 1, "arr": arr(.null, 2, .null, .null, .null, 1), "m": obj(["j": 2]), "x": 2,
        ])
    #expect(!direct.requiresReplace && direct.changes.isEmpty)
    // With duplicate keys only the first occurrence is updated.
    let first = try diff(["_id": 1, "a": 1], ["_id": 1, "a": 2])
    let duplicated = try BSONDocument([("_id", 1), ("a", 1), ("a", 1)])
    #expect(DocumentDiff.apply(first, to: duplicated) == (try BSONDocument([("_id", 1), ("a", 2), ("a", 1)])))
}

@Test("MongoDB field order and expressible keys")
func fieldOrderRules() {
    #expect(
        ["b", "10", "a", "9", "010", "_", "A"].sorted(by: DocumentDiff.fieldOrder) == [
            "9", "10", "010", "A", "_", "a", "b",
        ])
    #expect(!DocumentDiff.fieldOrder("5", "5"))
    #expect(DocumentDiff.fieldOrder("0", "00"))
    #expect(DocumentDiff.isExpressible("a$b"))
    #expect(!DocumentDiff.isExpressible("a.b"))
    #expect(!DocumentDiff.isExpressible("$a"))
    #expect(!DocumentDiff.isExpressible(""))
}

@Test("apply(update(a, b), a) == b for thousands of random document pairs", .spec("EDT-03"))
func diffProperty() throws {
    var random = RandomBSON(seed: 0xB150)
    var replaced = 0
    var byName = 0
    var minimal = 0
    for _ in 0..<3_000 {
        let original = random.topLevel(expressibleOnly: random.chance(80))
        let edited = random.mutate(original, depth: 0, protectID: true)
        guard let update = try DocumentDiff.update(from: original, to: edited) else {
            #expect(original == edited)
            continue
        }
        #expect(original != edited)
        #expect(!update.changes.isEmpty)
        let applied = DocumentDiff.apply(update, to: original)

        // Minimality: every set path changes something, every unset path existed, no path contains another.
        for (path, value) in update.set { #expect(original[path: path] != value, "\(path)") }
        for path in update.unset { #expect(original[path: path] != nil && edited[path: path] == nil, "\(path)") }
        let all = paths(update) + update.unset
        for a in all {
            #expect(!all.contains { $0 != a && $0.hasPrefix(a + ".") }, "\(a) overlaps")
        }

        if update.requiresReplace {
            replaced += 1
            // Same expressible top-level fields with byte-equal values; order may differ.
            let expressible = { (doc: BSONDocument) in
                Set(doc.keys.filter(DocumentDiff.isExpressible))
            }
            #expect(expressible(applied) == expressible(edited))
            for key in expressible(edited) { #expect(applied[key] == edited[key], "\(key)") }
        } else {
            if update.writesFields { byName += 1 } else { minimal += 1 }
            #expect(applied == edited, "\(ShellSyntax.render(original)) → \(ShellSyntax.render(edited))")
        }
    }
    // The generator exercises every outcome.
    #expect(replaced > 20)
    #expect(byName > 50)
    #expect(minimal > 1_000)
}

// MARK: - Field names compare by bytes

/// "Café" with a precomposed é, and with an e plus a combining acute accent: one name to Swift's `==`, two different
/// fields to MongoDB.
private let composed = "Caf\u{E9}"
private let decomposed = "Cafe\u{301}"

private func bytes(_ strings: [String]) -> [[UInt8]] { strings.map { Array($0.utf8) } }

/// A document from ordered fields whose names aren't literals.
private func fields(_ elements: [(String, BSONValue)]) throws -> BSONDocument { try BSONDocument(elements) }

@Test("renaming a field to another Unicode normalization writes the rename, never an empty update", .spec("EDT-03"))
func diffNormalizationRename() throws {
    #expect(composed == decomposed)
    let original = try fields([("_id", 1), ("name", "x"), (composed, 1)])
    let edited = try fields([("_id", 1), ("name", "x"), (decomposed, 1)])
    let update = try diff(original, edited)
    #expect(bytes(paths(update)) == bytes([decomposed]))
    #expect(bytes(update.unset) == bytes([composed]))
    #expect(!update.requiresReplace)
    #expect(!update.updateDocument.isEmpty)
    #expect(DocumentDiff.apply(update, to: original) == edited)
    #expect(
        update.conflictGuard(for: original)
            == (try fields([("_id", 1), (decomposed, ["$exists": false]), (composed, 1)])))

    // Renaming a field that isn't last moves it to the end, so only a replace keeps the order.
    let middle = try diff(
        fields([("_id", 1), (composed, 1), ("z", 2)]), fields([("_id", 1), (decomposed, 1), ("z", 2)]))
    #expect(middle.requiresReplace)

    let nested = try diff(
        fields([("_id", 1), ("m", .document(fields([(composed, 1)])))]),
        fields([("_id", 1), ("m", .document(fields([(decomposed, 1)])))]))
    #expect(bytes(paths(nested)) == bytes(["m.\(decomposed)"]))
    #expect(bytes(nested.unset) == bytes(["m.\(composed)"]))
}

@Test("fields whose names differ only in normalization are different fields, not duplicates", .spec("EDT-03"))
func diffNormalizationSiblings() throws {
    let original = try fields([("_id", 1), (composed, 1), (decomposed, 2)])
    let edited = try fields([("_id", 1), (composed, 1), (decomposed, 3)])
    let update = try diff(original, edited)
    #expect(!update.requiresReplace)
    #expect(bytes(paths(update)) == bytes([decomposed]))
    #expect(update.set.first?.value == 3)
    #expect(DocumentDiff.apply(update, to: original) == edited)
    // The guard reads the value of the field with exactly these bytes.
    #expect(update.conflictGuard(for: original) == (try fields([("_id", 1), (decomposed, 2)])))
}

@Test("a guard's path is looked up by bytes, through documents and arrays only", .spec("EDT-03"))
func valueAtPath() throws {
    let document = try fields([("a", obj(["b": arr(1, 2)])), (composed, 1)])
    #expect(DocumentDiff.value(atPath: "a.b.1", in: document) == 2)
    #expect(DocumentDiff.value(atPath: composed, in: document) == 1)
    #expect(DocumentDiff.value(atPath: decomposed, in: document) == nil)
    #expect(DocumentDiff.value(atPath: "a.b.1.c", in: document) == nil)  // through a number
    #expect(DocumentDiff.value(atPath: "a.x", in: document) == nil)
}

@Test("a replace is guarded by the whole original document, so it can't revert a concurrent change", .spec("EDT-03"))
func replaceGuardsWholeDocument() throws {
    // `$`-prefixed keys and "$field" strings stay literal inside `$literal`.
    let original: BSONDocument = ["_id": 1, "a": 1, "b": "$a", "$c": obj(["$d": 2])]
    let update = try diff(original, ["_id": 1, "b": "$a", "a": 1, "$c": obj(["$d": 2])])
    #expect(update.requiresReplace)
    let root: BSONValue = "$$ROOT"
    #expect(
        update.conflictGuard(for: original) == [
            "_id": 1, "$expr": obj(["$eq": arr(root, obj(["$literal": .document(original)]))]),
        ])
}

@Test("a replace too large to carry the whole document is guarded by its changed fields", .spec("EDT-03"))
func largeReplaceGuard() throws {
    let original: BSONDocument = ["_id": 1, "a": 1, "b": 2]
    let reordered = try diff(original, ["_id": 1, "b": 2, "a": 1])
    #expect(reordered.conflictGuard(for: original, wholeDocument: false) == ["_id": 1])  // no value changed
    let renamed = try diff(original, ["_id": 1, "x": 1, "b": 2])  // not the last field: a replace
    #expect(renamed.requiresReplace)
    #expect(
        renamed.conflictGuard(for: original, wholeDocument: false) == ["_id": 1, "x": obj(["$exists": false]), "a": 1])

    // One update statement holds the original (in the guard) and the replacement, under the server's 16 MiB limit.
    let half = DocumentUpdate.wholeDocumentGuardLimit / 2
    let large: BSONDocument = ["_id": 1, "s": .string(String(repeating: "x", count: half))]
    #expect(DocumentUpdate.canGuardWholeDocument(original, replacement: original))
    #expect(!DocumentUpdate.canGuardWholeDocument(large, replacement: large))
}

@Test("the in-memory engine evaluates both kinds of guard the way MongoDB does", .spec("EDT-03"))
func guardsInMemory() async throws {
    let client = try await InMemoryDatabaseConnector().connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let namespace = MongoNamespace(database: "qa_shop", collection: "guards")
    let original = try fields([("_id", 1), ("u", .undefined), ("n", .null), ("a", 1), ("s", "$a")])
    _ = try await client.insert([original], into: namespace)
    // A replace guard matches the document as loaded, and nothing once any field has changed.
    let reordered = try fields([("_id", 1), ("a", 1), ("u", .undefined), ("n", .null), ("s", "$a")])
    let replace = try diff(original, reordered)
    #expect(try await client.replace(replace.conflictGuard(for: original), with: reordered, in: namespace).matched == 1)
    #expect(try await client.replace(replace.conflictGuard(for: original), with: original, in: namespace).matched == 0)
    // Type guards match undefined and null, not a missing field.
    let edited = try fields([("_id", 1), ("a", 1), ("u", 2), ("n", 3), ("s", "$a")])
    let update = try diff(reordered, edited)
    let guarded = update.conflictGuard(for: reordered)
    #expect(try await client.update(guarded, with: update.updateDocument, in: namespace, multi: false).matched == 1)
    #expect(try await client.find(FindQuery(), in: namespace).documents == [edited])
    #expect(try await client.update(guarded, with: update.updateDocument, in: namespace, multi: false).matched == 0)
}

@Test("undefined and null originals are guarded by their type", .spec("EDT-03"))
func guardsUndefinedAndNullByType() throws {
    // The server refuses to compare with undefined, and `{ n: null }` would also match a field someone removed.
    let original = try fields([("_id", 1), ("u", .undefined), ("n", .null), ("k", 1)])
    let edited = try fields([("_id", 1), ("u", 1), ("n", 2), ("k", 1)])
    #expect(
        try diff(original, edited).conflictGuard(for: original) == [
            "_id": 1, "u": obj(["$type": "undefined"]), "n": obj(["$type": "null"]),
        ])
}
