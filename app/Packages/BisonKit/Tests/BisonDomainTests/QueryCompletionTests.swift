import BSONCore
import BisonDomain
import SuiteTestSupport
import Testing

private let schema: CollectionSchema = {
    let docs: [BSONDocument] = (0..<10).map { i in
        var fields: [(String, BSONValue)] = [
            ("_id", .objectId(ObjectId(bytes: (0..<12).map { $0 == 11 ? UInt8(i) : 0 })!)),
            ("status", .string(["paid", "new", "paid", "shipped"][i % 4])),
            ("age", i < 8 ? .int32(Int32(20 + i % 3)) : .string("unknown")),
            ("address", .document(["city": .string(["Kyiv", "Paris"][i % 2]), "zip": "01001"])),
            ("items", .array(BSONDocument(array: [.document(["sku": "a", "qty": 1])]))),
            ("createdAt", .date(Int64(i))),
            ("total", .int64(Int64(i % 2))),
            ("ratio", .double(0.5)),
        ]
        if i < 5 { fields.append(("status note", "x")) }
        if i == 0 { fields.append(("active", true)) }
        return try! BSONDocument(fields)
    }
    return SchemaInference.infer(from: docs)
}()

/// `|` marks the cursor.
private func complete(
    _ marked: String, _ field: QueryFieldKind = .filter, schema: CollectionSchema? = schema
) -> [CompletionItem] {
    let cursor = marked.utf16.firstIndex(of: 0x7C).map { marked.utf16.distance(from: marked.utf16.startIndex, to: $0) }
    return QueryCompletion.suggestions(
        in: marked.replacing("|", with: ""), cursor: cursor ?? marked.utf16.count, field: field, schema: schema)
}

private func labels(_ marked: String, _ field: QueryFieldKind = .filter, schema: CollectionSchema? = schema) -> [String]
{
    complete(marked, field, schema: schema).map(\.label)
}

@Test("top-level filter keys: every field path by presence, then top-level operators", .spec("QRY-03"))
func topLevelKeys() throws {
    let items = complete("{ |")
    #expect(
        items.map(\.label) == [
            "_id", "address", "address.city", "address.zip", "age", "createdAt", "items", "items.qty", "items.sku",
            "ratio", "status", "total", "status note", "active", "$and", "$comment", "$expr", "$nor", "$or", "$text",
        ])
    let status = try #require(items.first { $0.label == "status" })
    #expect(status.kind == .field)
    #expect(status.detail == "string 100% · in 100% of documents")
    #expect(items.first { $0.label == "age" }?.detail == "int32 80% · string 20% · in 100% of documents")
    // QA F-M9-5: a field in half the documents read "string 100%", as if always there.
    #expect(items.first { $0.label == "status note" }?.detail == "string 100% · in 50% of documents")
    #expect(items.first { $0.label == "$and" }?.kind == .operator)
    #expect(items.allSatisfy { $0.replacementRange == 2..<2 })
    // Keys that aren't plain identifiers are inserted quoted.
    #expect(items.first { $0.label == "status note" }?.insertText == #""status note""#)
    #expect(items.first { $0.label == "address.city" }?.insertText == "address.city")
}

@Test("partial words: prefix beats substring, case-insensitive, fields before operators", .spec("QRY-03"))
func partialKeys() throws {
    let items = complete("{ age: 1, AD|")
    #expect(items.map(\.label) == ["address", "address.city", "address.zip"])
    #expect(items.first?.replacementRange == 10..<12)

    #expect(labels("{ ta|") == ["status", "total", "status note"])
    #expect(labels("{ te|") == ["$text", "createdAt", "items", "items.qty", "items.sku", "status note"])
    #expect(labels("{ $o|") == ["$or"])
    #expect(labels("{ ci|") == ["address.city"])
    #expect(labels("{ zzz|").isEmpty)
    // The exact word typed isn't suggested again.
    #expect(labels("{ status|") == ["status note"])
    // Mid-word: the part before the cursor is what's matched.
    #expect(labels("{ ite|ms: 1 }") == ["items", "items.qty", "items.sku"])
}

@Test("nested objects suggest child fields relative to the enclosing path and field operators", .spec("QRY-03"))
func nestedKeys() {
    #expect(
        labels("{ address: { |") == [
            "city", "zip", "$all", "$elemMatch", "$eq", "$exists", "$gt", "$gte", "$in", "$lt", "$lte", "$mod",
            "$ne", "$nin", "$not", "$regex", "$size", "$type",
        ])
    #expect(labels("{ age: { $g|") == ["$gt", "$gte"])
    #expect(labels("{ age: { g|") == ["$gt", "$gte", "$regex"])
    #expect(labels("{ age: { $not: { $e|") == ["$elemMatch", "$eq", "$exists"])
    #expect(labels("{ items: { $elemMatch: { |").prefix(3) == ["qty", "sku", "$all"])
    #expect(labels("{ items: { $elemMatch: { |").contains("$or"))
    #expect(labels("{ items: [ { |").prefix(2) == ["qty", "sku"])
    #expect(labels("{ $expr: { |").isEmpty)
    #expect(labels("{ $or: [ { st|") == ["status", "status note"])
    #expect(labels("{ $or: [ { $|").contains("$text"))
    #expect(labels("{ items: { $elemMatch: { $or: [ { |").prefix(2) == ["qty", "sku"])
    #expect(!labels("{ items: { $elemMatch: { $or: [ { |").contains("$text"))
}

@Test("without a schema only operators and constructors are offered", .spec("QRY-03"))
func noSchema() {
    #expect(labels("{ |", schema: nil) == ["$and", "$comment", "$expr", "$nor", "$or", "$text"])
    #expect(labels("{ a: |", schema: nil).first == "ObjectId(…)")
    #expect(labels("{ a: |", .sort, schema: nil) == ["-1", "1"])
}

@Test("operator sets per field kind", .spec("QRY-03"))
func operatorsPerKind() {
    #expect(labels("{ |", .projection).first == "_id")
    #expect(!labels("{ |", .projection).contains { $0.hasPrefix("$") })
    #expect(labels("{ items: { |", .projection) == ["qty", "sku", "$elemMatch", "$meta", "$slice"])
    #expect(labels("{ items: { $elemMatch: { |", .projection).isEmpty)
    #expect(labels("{ |", .sort).count == 14)
    #expect(!labels("{ |", .sort).contains { $0.hasPrefix("$") })
    #expect(labels("{ address: { |", .sort).isEmpty)
    #expect(labels("{ |", .collation).first == "alternate")
    #expect(labels("{ loc|", .collation) == ["locale"])
    #expect(labels("{ a: { |", .collation).isEmpty)
}

@Test(
    "value position: enum values typed correctly, constructors, and the field's own constructor first", .spec("QRY-03"))
func values() throws {
    let status = complete("{ status: |")
    #expect(status.prefix(3).map(\.insertText) == [#""paid""#, #""new""#, #""shipped""#])
    #expect(status.first?.kind == .value)
    #expect(status.first?.detail == "string")
    #expect(status.contains { $0.insertText == "ObjectId(" && $0.kind == .constructor })
    #expect(status.contains { $0.label == "/regex/" && $0.insertText == "/" })
    #expect(status.contains { $0.label == "null" && $0.kind == .keyword })

    #expect(labels("{ _id: |").first == "ObjectId(…)")
    #expect(labels("{ createdAt: |").first == "ISODate(…)")
    #expect(labels("{ active: |").prefix(2) == ["true", "false"])
    let age = complete("{ age: |").prefix(4).map(\.insertText)
    #expect(age == ["NumberInt(", "20", "21", "22"])
    #expect(
        complete("{ total: |").prefix(3).map(\.insertText) == ["NumberLong(", #"NumberLong("0")"#, #"NumberLong("1")"#])
    #expect(complete("{ ratio: |").first?.insertText == "0.5")

    let typed = complete("{ status: pa|")
    #expect(typed.map(\.insertText) == [#""paid""#])
    #expect(typed.first?.replacementRange == 10..<12)
    #expect(labels("{ _id: Obj|") == ["ObjectId(…)"])
    #expect(labels("{ x: tr|") == ["true"])
    #expect(labels("{ x: true|").isEmpty)
    #expect(labels("{ address.city: |").prefix(2) == [#""Kyiv""#, #""Paris""#])
    #expect(labels(#"{ "address.city": |"#).prefix(2) == [#""Kyiv""#, #""Paris""#])
    #expect(labels("{ address: { city: |").prefix(2) == [#""Kyiv""#, #""Paris""#])
    #expect(labels("{ items: { $elemMatch: { sku: |").first == #""a""#)
}

@Test("value position under operators", .spec("QRY-03"))
func operatorValues() {
    #expect(labels("{ status: { $ne: |").first == #""paid""#)
    #expect(labels("{ status: { $in: [ |").first == #""paid""#)
    #expect(labels(#"{ status: { $in: [ "paid", |"#).first == #""paid""#)
    #expect(labels("{ status: { $in: |").isEmpty)
    #expect(labels("{ age: { $exists: |") == ["false", "true"])
    #expect(labels("{ age: { $type: |").prefix(2) == [#""int""#, #""string""#])
    #expect(labels("{ age: { $type: |").contains(#""number""#))
    #expect(labels("{ age: { $type: lo|") == [#""long""#])
    #expect(labels("{ items: { $type: |").first == #""object""#)
    #expect(labels("{ status: { $regex: |") == ["/regex/"])
    #expect(labels("{ items: { $size: |").isEmpty)
    #expect(labels("{ $and: [ |").isEmpty)
    #expect(labels("{ items: [ |").first == "ObjectId(…)")
}

@Test("projection, sort and collation values", .spec("QRY-03"))
func otherKindValues() {
    #expect(labels("{ name: |", .projection) == ["0", "1", "false", "true"])
    #expect(labels("{ items: { $meta: |", .projection) == [#""indexKey""#, #""searchScore""#, #""textScore""#])
    #expect(labels("{ items: { $slice: |", .projection).isEmpty)
    #expect(labels("{ items: [ |", .projection).isEmpty)
    #expect(labels("{ age: |", .sort) == ["-1", "1"])
    #expect(labels("{ age: { $meta: |", .sort).isEmpty)
    #expect(labels("{ $natural: |", .sort).isEmpty)
    #expect(labels("{ strength: |", .collation) == ["1", "2", "3", "4", "5"])
    #expect(labels("{ caseFirst: |", .collation) == [#""lower""#, #""off""#, #""upper""#])
    #expect(labels("{ unknown: |", .collation).isEmpty)
    #expect(labels("{ a: { b: |", .collation).isEmpty)
    #expect(labels("{ a: [ |", .collation).isEmpty)
}

// QA F-M6-2: `status: "p` offered nothing, while `status: p` offered "paid".
@Test("inside a string value, the field's string values complete inside the quotes", .spec("QRY-03"))
func valuesInsideStrings() throws {
    let open = complete(#"{ status: "pa|"#)
    #expect(open.map(\.label) == [#""paid""#])
    #expect(open.first?.insertText == #"paid""#)  // closes the string
    #expect(open.first?.replacementRange == 11..<13)  // what's typed after the quote
    #expect(complete(#"{ status: "p|" }"#).first?.insertText == "paid")  // already closed
    #expect(complete("{ status: 'sh|").first?.insertText == "shipped'")  // the same quote back
    #expect(labels(#"{ status: { $in: [ "n|"#) == [#""new""#])
    #expect(labels(#"{ status: { $type: "str|"#).isEmpty)  // aliases aren't the field's values
    #expect(labels(#"{ age: "1|"#).isEmpty)  // no string values
    #expect(labels(#"{ status: "pa|"#, .sort).isEmpty)
    // Quotes and backslashes in a value are escaped for the quote they go in.
    let quirky = SchemaInference.infer(from: [["q": #"it's "x" \ y"#], ["q": #"it's "x" \ y"#]])
    #expect(
        complete("{ q: 'it|", schema: quirky).first?.insertText == #"it\'s "x" \\ y'"#)
    // Inside a finished string the rest of it is replaced too, without another quote (QA review D5).
    let middle = complete(#"{ status: "pai|d" }"#)
    #expect(middle.first?.insertText == "paid" && middle.first?.replacementRange == 11..<15)
    // Line breaks and other control characters are written as escapes, so the text still parses.
    let lines = SchemaInference.infer(from: [["q": "a\nb\u{1}\u{2028}"], ["q": "a\nb\u{1}\u{2028}"]])
    #expect(complete(#"{ q: "a|"#, schema: lines).first?.insertText == #"a\nb\u0001\u2028""#)
}

@Test("nothing to suggest: empty text, keys being quoted, comments, regexes, calls and after values", .spec("QRY-03"))
func noSuggestions() {
    #expect(labels("").isEmpty)
    #expect(labels("|").isEmpty)
    #expect(labels("{ a: 1 } |").isEmpty)
    #expect(labels(#"{ "sta|"#).isEmpty)
    #expect(labels("{ a: 1 // st|").isEmpty)
    #expect(labels("{ a: /st|").isEmpty)
    #expect(labels("{ a: 1 |").isEmpty)
    #expect(labels("{ _id: ObjectId(|").isEmpty)
    #expect(labels("{ _id: ObjectId( \n |").isEmpty)
    #expect(labels("{ age: { $in: [ NumberInt(|").isEmpty)
}

@Test("completion items are identifiable and keep their fields")
func completionItemBasics() {
    let item = CompletionItem(label: "a", insertText: "a", kind: .field, replacementRange: 0..<1)
    #expect(item.id == "field:a")
    #expect(item.detail == nil)
    #expect(QueryFieldKind.allCases.count == 4)
}
