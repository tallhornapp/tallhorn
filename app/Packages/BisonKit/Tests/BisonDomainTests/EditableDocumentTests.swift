import BSONCore
import BisonDomain
import Foundation
import SuiteTestSupport
import Testing

private let sample: BSONDocument = [
    "_id": .objectId(ObjectId(hex: "650000000000000000000001")!),
    "name": "Widget",
    "price": .decimal128(Decimal128("19.90")!),
    "stock": .int64(9_007_199_254_740_993),
    "tags": arr("a", "b", "c"),
    "dims": obj(["w": 1.5, "h": 2]),
    "bin": .binary(BSONBinary(subtype: 5, data: [1, 2, 3])),
]

private func id(_ doc: EditableDocument, _ path: String...) throws -> EditableDocument.NodeID {
    var parent: EditableDocument.NodeID?
    var found: EditableDocument.NodeID?
    for component in path {
        found = doc.children(of: parent).first { doc.displayKey(of: $0) == component }
        parent = try #require(found, "no node at \(path)")
    }
    return try #require(found)
}

@Test("an untouched tree gives back the original bytes, duplicates and odd types included", .spec("EDT-01", "EDT-02"))
func untouchedRoundTrip() throws {
    let odd = try BSONDocument([
        ("_id", 1), ("a", 1), ("a", .code("x")), ("u", .undefined), ("n", .double(-0.0)), ("d", .double(.nan)),
    ])
    for document in [sample, odd, BSONDocument()] {
        #expect(EditableDocument(document).document == document)
    }
    var random = RandomBSON(seed: 7)
    for _ in 0..<200 {
        let document = random.topLevel(expressibleOnly: false)
        let tree = EditableDocument(document)
        #expect(tree.document == document)
        // Empty names that came with the document are valid (MongoDB 5.0+ allows them, QA F-M7-2), and the
        // generator never repeats a key within one object.
        #expect(tree.isValid, "\(ShellSyntax.render(document))")
    }
}

@Test("an empty field name is flagged only when the user typed it, not when it came with the document", .spec("EDT-01"))
func loadedEmptyNames() throws {
    let document = try BSONDocument([("_id", 1), ("", "e"), ("m", .document(try BSONDocument([("", 1), ("k", 2)])))])
    var tree = EditableDocument(document)
    #expect(tree.isValid)
    let empty = try id(tree, "")
    #expect(tree.issue(for: empty) == nil)
    // Renamed away and back: still the document's own name.
    try tree.rename(empty, to: "x")
    try tree.rename(empty, to: "")
    #expect(tree.issue(for: empty) == nil)
    // A name the user clears is flagged, nested and at the top level; the loaded empty name it now collides
    // with is a duplicate.
    let k = try id(tree, "m", "k")
    try tree.rename(k, to: "")
    #expect(tree.issues[k] == .emptyKey)
    #expect(tree.issues[try #require(tree.children(of: try id(tree, "m")).first)] == .duplicateKey(""))
    let added = try tree.addField(named: "y")
    try tree.rename(added, to: "")
    #expect(tree.issue(for: added) == .emptyKey)
    #expect(tree.issue(for: empty) == .duplicateKey(""))
}

@Test("editing one scalar keeps every other value byte-exact and diffs to one path", .spec("EDT-01", "EDT-03"))
func editScalarThenDiff() throws {
    var tree = EditableDocument(sample)
    try tree.setText("24", for: id(tree, "dims", "h"))
    let edited = tree.document
    #expect(edited["stock"] == .int64(9_007_199_254_740_993))
    #expect(edited["price"] == .decimal128(Decimal128("19.90")!))
    #expect(edited[path: "dims.h"] == .int32(24))
    let update = try #require(try DocumentDiff.update(from: sample, to: edited))
    #expect(update.set.map(\.path) == ["dims.h"])
    #expect(DocumentDiff.apply(update, to: sample) == edited)
}

@Test("invalid text stays on the node with its error until fixed", .spec("EDT-01", "EDT-04"))
func invalidText() throws {
    var tree = EditableDocument(sample)
    let stock = try id(tree, "stock")
    #expect(throws: EditError.outOfRange(.int64)) { try tree.setText("9223372036854775808", for: stock) }
    #expect(tree[stock]?.pendingText == "9223372036854775808")
    #expect(tree.editText(of: stock) == "9223372036854775808")
    #expect(tree.issues[stock] == .outOfRange(.int64))
    #expect(!tree.isValid)
    #expect(tree.document == sample)

    try tree.setText("-5", for: stock)
    #expect(tree[stock]?.pendingText == nil)
    #expect(tree.issues.isEmpty)
    #expect(tree.editText(of: stock) == "-5")
    #expect(tree.document["stock"] == .int64(-5))
}

// QA F-M7-3: Escape didn't revert a pending rename.
@Test("Escape drops the name or value being typed: the field keeps what it had", .spec("EDT-01"))
func revertPendingEdits() throws {
    var tree = EditableDocument(sample)
    let name = try id(tree, "name")
    try tree.setPendingKey("a\0b", for: name)
    #expect(throws: EditError.keyContainsNUL) { try tree.commitKey(for: name) }
    #expect(tree[name]?.keyError != nil)
    tree.revertPendingKey(for: name)
    #expect(tree[name]?.pendingKey == nil && tree[name]?.keyError == nil && tree.editKey(of: name) == "name")
    try tree.setPendingKey("title", for: name)
    tree.revertPendingKey(for: name)
    #expect(tree.editKey(of: name) == "name" && tree.document == sample)
    let stock = try id(tree, "stock")
    #expect(throws: EditError.self) { try tree.setText("x", for: stock) }
    tree.revertPendingText(for: stock)
    #expect(tree[stock]?.pendingText == nil && tree.issues.isEmpty && tree.document == sample)
    #expect(!tree.hasPendingEdits())
}

@Test("text edits keep the binary subtype and use the given time zone", .spec("EDT-01", "EDT-08"))
func textEditsKeepContext() throws {
    var tree = EditableDocument(["_id": 1, "bin": .binary(BSONBinary(subtype: 5, data: [1])), "at": .date(0)])
    try tree.setText("AAE=", for: id(tree, "bin"))
    #expect(tree.document["bin"] == .binary(BSONBinary(subtype: 5, data: [0, 1])))
    let berlin = try #require(TimeZone(identifier: "Europe/Berlin"))
    #expect(tree.editText(of: try id(tree, "at"), timeZone: berlin) == "1970-01-01T01:00:00.000+01:00")
    try tree.setText("2026-09-28 16:05:07.500", for: id(tree, "at"), timeZone: berlin)
    #expect(tree.document["at"] == .date(1_790_604_307_500))
    let object = try tree.addField(named: "obj", value: obj(["x": 1]))
    #expect(throws: EditError.readOnly(.object)) { try tree.setText("{}", for: object) }
}

@Test("renaming, duplicate and empty keys", .spec("EDT-01"))
func renaming() throws {
    var tree = EditableDocument(sample)
    let name = try id(tree, "name")
    try tree.rename(name, to: "title")
    #expect(tree.document.keys == ["_id", "title", "price", "stock", "tags", "dims", "bin"])
    try tree.rename(name, to: "title")

    try tree.rename(name, to: "price")
    #expect(tree.issues[name] == .duplicateKey("price"))
    #expect(tree.issues[try id(tree, "price")] == .duplicateKey("price"))
    try tree.rename(name, to: "")
    #expect(tree.issues[name] == .emptyKey)

    let w = try id(tree, "dims", "w")
    try tree.rename(w, to: "h")
    #expect(tree.issues[w] == .duplicateKey("h"))

    #expect(throws: EditError.keyContainsNUL) { try tree.rename(name, to: "a\0b") }
    #expect(throws: EditError.invalidOperation) { try tree.rename(id(tree, "tags", "0"), to: "x") }
    #expect(throws: EditError.identifierLocked) { try tree.rename(id(tree, "_id"), to: "id") }
}

@Test("the top-level _id is locked for updates and editable for new documents", .spec("EDT-01"))
func identifierLock() throws {
    var locked = EditableDocument(sample)
    let lockedID = try id(locked, "_id")
    #expect(throws: EditError.identifierLocked) { try locked.setText("650000000000000000000002", for: lockedID) }
    #expect(throws: EditError.identifierLocked) { try locked.delete(lockedID) }
    #expect(throws: EditError.identifierLocked) { try locked.changeType(of: lockedID, to: .string) }
    #expect(throws: EditError.identifierLocked) { try locked.setValue(1, for: lockedID) }
    #expect(throws: EditError.identifierLocked) { try locked.replaceWithDefault(of: lockedID, type: .int32) }
    #expect(try locked.moveDown(lockedID))

    var open = EditableDocument(sample, lockIdentifier: false)
    #expect(!open.lockIdentifier)
    try open.setText("650000000000000000000002", for: id(open, "_id"))
    #expect(open.document["_id"] == .objectId(ObjectId(hex: "650000000000000000000002")!))
    // Nested `_id` fields are ordinary fields.
    var nested = EditableDocument(["_id": 1, "sub": obj(["_id": 2])])
    try nested.setValue(3, for: id(nested, "sub", "_id"))
    #expect(nested.document == ["_id": 1, "sub": obj(["_id": 3])])
}

@Test("changing a type converts exactly or throws, and can replace with a default", .spec("EDT-01"))
func changingTypes() throws {
    var tree = EditableDocument(sample)
    let stock = try id(tree, "stock")
    #expect(throws: EditError.inexact(from: .int64, to: .double)) { try tree.changeType(of: stock, to: .double) }
    try tree.changeType(of: stock, to: .decimal128)
    #expect(tree.document["stock"] == .decimal128(Decimal128("9007199254740993")!))
    #expect(tree[stock]?.type == .decimal128)

    let tags = try id(tree, "tags")
    try tree.changeType(of: tags, to: .object)
    #expect(tree.document["tags"] == obj(["0": "a", "1": "b", "2": "c"]))
    #expect(tree.children(of: tags).count == 3)
    #expect(tree.displayKey(of: tree.children(of: tags)[1]) == "1")

    // Converting a container uses its edited children.
    try tree.setText("x", for: id(tree, "tags", "1"))
    try tree.changeType(of: tags, to: .array)
    #expect(tree.document["tags"] == arr("a", "x", "c"))

    // An object with named fields isn't an array: converting it would drop the names.
    let dims = try id(tree, "dims")
    #expect(throws: EditError.notConvertible(from: .object, to: .array)) { try tree.changeType(of: dims, to: .array) }
    #expect(tree.document["dims"] == obj(["w": 1.5, "h": 2]))

    try tree.replaceWithDefault(of: stock, type: .date, nowMillis: 5)
    #expect(tree.document["stock"] == .date(5))
    #expect(throws: EditError.readOnly(.other)) { try tree.replaceWithDefault(of: stock, type: .other) }
}

@Test("adding fields and array elements", .spec("EDT-01"))
func addingNodes() throws {
    var tree = EditableDocument(["_id": 1, "a": 1, "list": arr(1, 2), "sub": obj(["x": 1])])
    let first = try tree.addField()
    let second = try tree.addField(value: 2)
    #expect(tree[first]?.key == "field")
    #expect(tree[second]?.key == "field2")
    try tree.addField(named: "afterA", value: true, after: id(tree, "a"))
    let sub = try id(tree, "sub")
    try tree.addField(named: "y", value: .null, in: sub)
    #expect(
        tree.document == [
            "_id": 1, "a": 1, "afterA": true, "list": arr(1, 2), "sub": obj(["x": 1, "y": .null]), "field": "",
            "field2": 2,
        ])

    let list = try id(tree, "list")
    try tree.addElement(3, to: list)
    try tree.addElement(0, to: list, after: tree.children(of: list)[0])
    #expect(tree.document["list"] == arr(1, 0, 2, 3))
    #expect(tree.path(of: tree.children(of: list)[3]) == ["list", "3"])

    #expect(throws: EditError.invalidOperation) { try tree.addField(named: "k", in: list) }
    #expect(throws: EditError.invalidOperation) { try tree.addElement(1, to: sub) }
    #expect(throws: EditError.invalidOperation) { try tree.addField(named: "k", after: tree.children(of: list)[0]) }
    #expect(throws: EditError.keyContainsNUL) { try tree.addField(named: "a\0") }
}

@Test("deleting and moving nodes", .spec("EDT-01"))
func deletingAndMoving() throws {
    var tree = EditableDocument(["_id": 1, "a": 1, "b": 2, "list": arr(1, 2, 3), "sub": obj(["x": obj(["deep": 1])])])
    let list = try id(tree, "list")
    let middle = tree.children(of: list)[1]
    try tree.delete(middle)
    #expect(tree[middle] == nil)
    #expect(tree.document["list"] == arr(1, 3))
    #expect(tree.displayKey(of: tree.children(of: list)[1]) == "1")

    let deep = try id(tree, "sub", "x", "deep")
    try tree.delete(id(tree, "sub", "x"))
    #expect(tree[deep] == nil)
    #expect(tree.document["sub"] == obj([:]))

    let b = try id(tree, "b")
    #expect(try tree.moveUp(b))
    #expect(tree.document.keys == ["_id", "b", "a", "list", "sub"])
    #expect(try tree.moveDown(b))
    #expect(try !tree.moveDown(id(tree, "sub")))
    #expect(try !tree.moveUp(id(tree, "_id")))
    #expect(try tree.moveDown(tree.children(of: list)[0]))
    #expect(tree.document["list"] == arr(3, 1))

    #expect(throws: EditError.invalidOperation) { try tree.delete(middle) }
    #expect(throws: EditError.invalidOperation) { try tree.moveUp(middle) }
    #expect(throws: EditError.invalidOperation) { try tree.setText("1", for: middle) }
    #expect(tree.displayKey(of: middle).isEmpty)
    #expect(tree.editText(of: middle).isEmpty)
    #expect(tree.children(of: middle).isEmpty)
}

@Test("setting a container value rebuilds its rows but keeps the node id", .spec("EDT-01", "EDT-02"))
func settingContainers() throws {
    var tree = EditableDocument(["_id": 1, "v": 1])
    let v = try id(tree, "v")
    try tree.setValue(obj(["k": arr(1, 2)]), for: v)
    #expect(tree[v]?.type == .object)
    let k = try #require(tree.children(of: v).first)
    #expect(tree[k]?.parent == v)
    #expect(tree.children(of: k).count == 2)
    try tree.setValue("flat", for: v)
    #expect(tree[k] == nil)
    #expect(tree.children(of: v).isEmpty)
    #expect(tree.document == ["_id": 1, "v": "flat"])
    #expect(throws: EditError.readOnly(.null)) { try tree.setText("x", for: tree.addField(value: .null)) }
}

@Test("random tree edits always diff and apply back to the tree's document", .spec("EDT-01", "EDT-03"))
func treeEditsProperty() throws {
    var random = RandomBSON(seed: 42)
    for _ in 0..<300 {
        let original = random.topLevel()
        var tree = EditableDocument(original)
        for _ in 0..<random.int(1...4) {
            let all = allNodes(tree).filter { tree[$0]?.key != "_id" || tree[$0]?.parent != nil }
            guard !all.isEmpty else { break }
            let node = random.pick(all)
            switch random.int(0...4) {
            case 0: try? tree.setValue(random.scalar(), for: node)
            case 1: try? tree.delete(node)
            case 2: try? tree.addField(value: random.scalar())
            case 3: try? tree.changeType(of: node, to: random.pick(BSONEditType.menuTypes), nowMillis: 0)
            default: _ = try? tree.moveDown(node)
            }
        }
        let edited = tree.document
        guard tree.isValid, let update = try DocumentDiff.update(from: original, to: edited) else { continue }
        if !update.requiresReplace { #expect(DocumentDiff.apply(update, to: original) == edited) }
    }
}

// MARK: - Typing (pending text and field names)

@Test("typed text stays exactly as typed until committed, so 20 typed over 15.0 saves 20.0", .spec("EDT-01"))
func typingDoubleKeepsText() throws {
    var tree = EditableDocument(["_id": 1, "price": 15.0])
    let price = try id(tree, "price")
    #expect(tree.editText(of: price) == "15.0")
    // Every keystroke reaches the model; none of them is parsed or rewritten to "2.0".
    for typed in ["", "2", "20"] {
        try tree.setPendingText(typed, for: price)
        #expect(tree.editText(of: price) == typed)
        #expect(tree.document["price"] == 15.0)
    }
    #expect(tree.hasPendingEdits())
    try tree.commitText(for: price)
    #expect(tree.document["price"] == 20.0)
    #expect(tree.editText(of: price) == "20.0")
    #expect(!tree.hasPendingEdits())

    try tree.setPendingText("15", for: price)
    let committed1 = tree.commitPendingEdits()
    #expect(committed1)
    #expect(tree.document["price"] == 15.0)
}

@Test("a whole date can be typed character by character", .spec("EDT-01", "EDT-08"))
func typingDate() throws {
    var tree = EditableDocument(["_id": 1, "at": .date(0)])
    let at = try id(tree, "at")
    let text = "2026-09-28T14:05:00.123Z"
    for length in 1...text.count {
        let typed = String(text.prefix(length))
        try tree.setPendingText(typed, for: at)
        #expect(tree.editText(of: at) == typed)
    }
    try tree.commitText(for: at)
    #expect(tree.document["at"] == .date(1_790_604_300_123))
    #expect(tree[at]?.pendingText == nil)
}

@Test("committing invalid text keeps it with its error; fixing it clears both", .spec("EDT-01"))
func committingInvalidText() throws {
    var tree = EditableDocument(sample)
    let stock = try id(tree, "stock")
    try tree.setPendingText("12x", for: stock)
    #expect(tree.issue(for: stock) == nil)  // not checked while typing
    #expect(throws: EditError.invalidInteger(.int64)) { try tree.commitText(for: stock) }
    #expect(tree.editText(of: stock) == "12x")
    #expect(tree.issue(for: stock) == .invalidInteger(.int64))
    #expect(tree.issues[stock] == .invalidInteger(.int64))
    let committedInvalid = tree.commitPendingEdits()
    #expect(!committedInvalid)
    #expect(tree.document == sample)

    try tree.setPendingText("12x", for: stock)  // the field sending the same text again isn't typing
    #expect(tree.issue(for: stock) == .invalidInteger(.int64))
    try tree.setPendingText("12", for: stock)
    #expect(tree.issue(for: stock) == nil)  // typing again clears the old error until the next commit
    let committed2 = tree.commitPendingEdits()
    #expect(committed2)
    #expect(tree.document["stock"] == .int64(12))

    // Committing the text a value already has leaves the document byte-exact.
    try tree.setPendingText("19.90", for: id(tree, "price"))
    try tree.commitText(for: id(tree, "price"))
    try tree.commitText(for: id(tree, "price"))  // nothing pending: no-op
    #expect(tree.document["price"] == .decimal128(Decimal128("19.90")!))
    #expect(throws: EditError.readOnly(.object)) { try tree.setPendingText("{}", for: id(tree, "dims")) }
    #expect(throws: EditError.identifierLocked) { try tree.setPendingText("x", for: id(tree, "_id")) }
}

@Test("a typed field name applies when committed, and a bad one stays pending with its error", .spec("EDT-01"))
func typingFieldNames() throws {
    var tree = EditableDocument(sample)
    let name = try id(tree, "name")
    try tree.setPendingKey("ti", for: name)
    try tree.setPendingKey("title", for: name)
    #expect(tree.editKey(of: name) == "title")
    #expect(tree.document.keys.contains("name"))
    #expect(tree.hasPendingEdits())
    let committed3 = tree.commitPendingEdits()
    #expect(committed3)
    #expect(tree.document.keys == ["_id", "title", "price", "stock", "tags", "dims", "bin"])
    #expect(tree.editKey(of: name) == "title")
    try tree.commitKey(for: name)  // nothing pending: no-op

    try tree.setPendingKey("a\u{0}b", for: name)
    #expect(throws: EditError.keyContainsNUL) { try tree.commitKey(for: name) }
    #expect(tree.editKey(of: name) == "a\u{0}b")
    try tree.setPendingKey("a\u{0}b", for: name)  // sent again by the field: still an error
    #expect(tree.issue(for: name) == .keyContainsNUL)
    #expect(tree.issues[name] == .keyContainsNUL)
    let failed = tree.commitPendingEdits()
    #expect(!failed)
    #expect(tree.document.keys.contains("title"))
    try tree.setPendingKey("title", for: name)  // typed back: nothing left to apply
    #expect(!tree.hasPendingEdits())
    #expect(tree.issue(for: name) == nil)

    #expect(throws: EditError.invalidOperation) { try tree.setPendingKey("x", for: id(tree, "tags", "0")) }
    #expect(throws: EditError.identifierLocked) { try tree.setPendingKey("id", for: id(tree, "_id")) }
    #expect(tree.editKey(of: try id(tree, "tags", "0")) == "0")

    // A name still being typed survives a change to the field's value or type.
    let stock = try id(tree, "stock")
    try tree.setPendingKey("count", for: stock)
    try tree.setText("5", for: stock)
    try tree.changeType(of: stock, to: .int32)
    #expect(tree.editKey(of: stock) == "count")
    try tree.commitKey(for: stock)
    #expect(tree.document["count"] == .int32(5))
}

@Test("field names are compared by their bytes, like MongoDB does", .spec("EDT-01", "EDT-03"))
func fieldNamesCompareByBytes() throws {
    let composed = "Caf\u{E9}"
    let decomposed = "Cafe\u{301}"
    var tree = EditableDocument(try fields([("_id", 1), (composed, 1)]))
    let field = try #require(tree.children(of: nil).last)
    try tree.rename(field, to: decomposed)
    #expect(tree.document.keys.last.map { Array($0.utf8) } == Array(decomposed.utf8))

    // Two names that only look the same are not duplicates.
    var siblings = EditableDocument(try fields([("_id", 1), (composed, 1), (decomposed, 2)]))
    #expect(siblings.isValid)
    let both = siblings.children(of: nil).dropFirst()
    #expect(both.allSatisfy { siblings.issue(for: $0) == nil })
    try siblings.rename(try #require(both.last), to: composed)
    #expect(both.allSatisfy { siblings.issue(for: $0) == .duplicateKey(composed) })
}

@Test("the issue for one field matches the document's issues", .spec("EDT-01"))
func issueForOneField() throws {
    var tree = EditableDocument(["_id": 1, "a": 1, "b": 2, "list": arr(1, 2), "sub": obj(["x": 1, "y": 2])])
    try tree.rename(id(tree, "b"), to: "a")
    try tree.rename(id(tree, "sub", "y"), to: "")
    #expect(throws: EditError.self) { try tree.setText("nope", for: id(tree, "list", "0")) }
    for node in allNodes(tree) { #expect(tree.issue(for: node) == tree.issues[node]) }
    #expect(tree.issues.count == 4)
    #expect(tree.issue(for: try id(tree, "sub")) == nil)
    #expect(tree.issue(for: try id(tree, "list", "1")) == nil)  // array elements have no names to check

    // A field that's gone has no text, name or issue.
    let x = try id(tree, "sub", "x")
    try tree.delete(x)
    #expect(tree.editKey(of: x).isEmpty && tree.issue(for: x) == nil)
}

/// A document from ordered fields whose names aren't literals.
private func fields(_ elements: [(String, BSONValue)]) throws -> BSONDocument { try BSONDocument(elements) }

private func allNodes(_ tree: EditableDocument) -> [EditableDocument.NodeID] {
    var result: [EditableDocument.NodeID] = []
    var queue = tree.rootIDs
    while let next = queue.popLast() {
        result.append(next)
        queue += tree.children(of: next)
    }
    return result.sorted()
}
