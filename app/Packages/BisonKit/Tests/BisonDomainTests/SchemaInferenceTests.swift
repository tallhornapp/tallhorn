import BSONCore
import BisonDomain
import BisonTestSupport
import Foundation
import SuiteCore
import SuiteTestSupport
import Testing

private func oid(_ n: Int) -> BSONValue {
    .objectId(ObjectId(bytes: (0..<12).map { $0 == 11 ? UInt8(n % 256) : UInt8($0) })!)
}

private func d(_ document: BSONDocument) -> BSONValue { .document(document) }
private func a(_ values: BSONValue...) -> BSONValue { .array(BSONDocument(array: values)) }

private let people: [BSONDocument] = [
    ["name": "Ann", "_id": oid(1), "age": 30, "address": d(["city": "Kyiv", "zip": "01001"]), "tags": a("a", "b")],
    ["_id": oid(2), "name": "Bob", "age": "31", "address": d(["city": "Paris"]), "tags": a("a")],
    ["_id": oid(3), "name": "Cy", "age": 40, "items": a(d(["sku": "x", "qty": 1]), d(["sku": "y"])), "tags": a()],
    ["_id": oid(4), "name": .null, "address": .null, "items": a(d(["sku": "x"]), 5)],
]

@Test(
    "paths descend into sub-documents and arrays of documents, keeping first-seen order with _id first", .spec("SCH-01")
)
func schemaPaths() {
    let schema = SchemaInference.infer(from: people)
    #expect(schema.sampleSize == 4)
    #expect(!schema.isTruncated)
    #expect(
        schema.fields.map(\.path) == [
            "_id", "name", "age", "address", "address.city", "address.zip", "tags", "items", "items.sku", "items.qty",
        ])
    #expect(schema["address.zip"]?.components == ["address", "zip"])
    #expect(schema["address.zip"]?.name == "zip")
    #expect(schema["nope"] == nil)
    #expect(schema.descendants(of: ["address"]).map(\.name) == ["city", "zip"])
    #expect(
        schema.descendants(of: [], directOnly: true).map(\.path) == ["_id", "name", "age", "address", "tags", "items"])
}

@Test("type histograms with percentages, and presence of sampled documents", .spec("SCH-01"))
func schemaTypesAndPresence() throws {
    let schema = SchemaInference.infer(from: people)
    let age = try #require(schema["age"])
    #expect(age.documentCount == 3)
    #expect(age.presence == 0.75)
    #expect(age.types.map(\.type) == [.int32, .string])
    #expect(age.types.map(\.count) == [2, 1])
    #expect(age.typeSummary == "int32 67% · string 33%")
    #expect(age.dominantType == .int32)

    let name = try #require(schema["name"])
    #expect(name.presence == 1)
    #expect(name.types.map(\.type) == [.string, .null])

    let address = try #require(schema["address"])
    #expect(address.types.map(\.type) == [.document, .null])
    #expect(schema["address.city"]?.presence == 0.5)
    #expect(schema["address.zip"]?.presence == 0.25)

    let tags = try #require(schema["tags"])
    #expect(tags.types.map(\.type) == [.array])
    #expect(tags.arrayElementTypes.map(\.type) == [.string])
    #expect(tags.arrayElementTypes.first?.count == 3)
    #expect(tags.typeSummary == "array 100% (string)")

    // Documents inside arrays reuse the array's path; presence counts documents, types count values.
    let sku = try #require(schema["items.sku"])
    #expect(sku.documentCount == 2)
    #expect(sku.presence == 0.5)
    #expect(sku.types.first?.count == 3)
    let items = try #require(schema["items"])
    #expect(items.arrayElementTypes.map(\.type) == [.document, .int32])
    #expect(items.examples == [5])
}

@Test("every BSON type gets its schema name and $type alias", .spec("SCH-01"))
func schemaTypeNames() {
    let values: [(BSONValue, String, String)] = [
        (.double(1.5), "double", "double"), (.string("s"), "string", "string"), (.document([:]), "document", "object"),
        (.array(BSONDocument(array: [])), "array", "array"),
        (.binary(BSONBinary(subtype: 0, data: [])), "binary", "binData"), (.undefined, "undefined", "undefined"),
        (oid(1), "objectId", "objectId"), (.bool(true), "bool", "bool"), (.date(0), "date", "date"),
        (.null, "null", "null"), (.regex(BSONRegex(pattern: "a", options: "")), "regex", "regex"),
        (.dbPointer(namespace: "a.b", id: ObjectId(bytes: Array(repeating: 0, count: 12))!), "dbPointer", "dbPointer"),
        (.code("x"), "javascript", "javascript"), (.symbol("x"), "symbol", "symbol"),
        (.codeWithScope(code: "x", scope: [:]), "javascriptWithScope", "javascriptWithScope"),
        (.int32(1), "int32", "int"), (.timestamp(BSONTimestamp(t: 1, i: 1)), "timestamp", "timestamp"),
        (.int64(1), "int64", "long"), (.decimal128(Decimal128("1.5")!), "decimal", "decimal"),
        (.minKey, "minKey", "minKey"), (.maxKey, "maxKey", "maxKey"),
    ]
    for (value, name, alias) in values {
        #expect(FieldType(value).rawValue == name)
        #expect(FieldType(value).queryAlias == alias)
    }
    #expect(Set(values.map { FieldType($0.0) }).count == FieldType.allCases.count)
}

@Test("examples are distinct scalars in first-seen order, capped", .spec("SCH-01"))
func schemaExamples() throws {
    let docs: [BSONDocument] = (0..<10).map { ["n": .int32(Int32($0 % 7)), "d": d(["x": 1])] }
    let schema = SchemaInference.infer(from: docs + [["n": 0]])
    #expect(schema["n"]?.examples == [0, 1, 2, 3, 4])
    #expect(schema["d"]?.examples == [])
    let capped = SchemaInference.infer(from: docs, options: SchemaInference.Options(maxExamples: 2))
    #expect(capped["n"]?.examples == [0, 1])
}

@Test("enum values: fewer than 20 distinct repeating scalars, most frequent first, typed exactly", .spec("SCH-01"))
func schemaEnums() throws {
    let statuses = ["paid", "new", "paid", "shipped", "paid", "new"]
    var docs: [BSONDocument] = statuses.map { ["status": .string($0)] }
    docs += [["status": .null], ["status": d(["nested": 1])]]
    let schema = SchemaInference.infer(from: docs)
    #expect(schema["status"]?.enumValues == ["paid", "new", "shipped"])

    let numbers: [BSONDocument] = [
        ["v": .int64(5)], ["v": .int64(5)], ["v": .double(1.5)], ["v": .decimal128(Decimal128("2.50")!)],
        ["v": true], ["v": .int32(5)],
    ]
    #expect(
        SchemaInference.infer(from: numbers)["v"]?.enumValues == [
            .int64(5), 1.5, .decimal128(Decimal128("2.50")!), true, .int32(5),
        ])

    // 19 distinct values qualify; 20 don't.
    let nineteen: [BSONDocument] = (0..<38).map { ["k": .int32(Int32($0 % 19))] }
    #expect(SchemaInference.infer(from: nineteen)["k"]?.enumValues?.count == 19)
    let twenty: [BSONDocument] = (0..<40).map { ["k": .int32(Int32($0 % 20))] }
    #expect(SchemaInference.infer(from: twenty)["k"]?.enumValues == nil)

    // Unique values (like _id) aren't an enum, nor are long strings or fields without enum-friendly scalars.
    #expect(SchemaInference.infer(from: people)["_id"]?.enumValues == nil)
    #expect(SchemaInference.infer(from: people)["name"]?.enumValues == nil)
    let long = String(repeating: "x", count: 101)
    let longDocs: [BSONDocument] = [["s": "a"], ["s": "a"], ["s": .string(long)], ["s": "a"]]
    #expect(SchemaInference.infer(from: longDocs)["s"]?.enumValues == nil)
    #expect(SchemaInference.infer(from: [["d": .date(1)], ["d": .date(1)]])["d"]?.enumValues == nil)

    // Array elements count as values of the array's path.
    #expect(SchemaInference.infer(from: people)["tags"]?.enumValues == ["a", "b"])
}

@Test("depth and field-count limits stop descending and mark truncation", .spec("SCH-01"))
func schemaLimits() {
    var deep: BSONValue = 1
    for _ in 0..<30 { deep = .document(["n": deep]) }
    let doc: BSONDocument = [
        "root": deep, "list": a(a(d(["x": 1]))),
    ]
    let schema = SchemaInference.infer(from: [doc], options: SchemaInference.Options(maxDepth: 3))
    #expect(schema.fields.map(\.path) == ["root", "root.n", "root.n.n", "list"])
    #expect(schema["root.n.n"]?.types.map(\.type) == [.document])
    #expect(schema["list"]?.arrayElementTypes.map(\.type) == [.array, .document])

    let shallow = SchemaInference.infer(from: [doc], options: SchemaInference.Options(maxDepth: 1))
    #expect(shallow.fields.map(\.path) == ["root", "list"])
    #expect(shallow["list"]?.arrayElementTypes == [])

    let wide = SchemaInference.infer(
        from: [["a": 1, "b": d(["c": 1]), "d": 2]], options: SchemaInference.Options(maxFields: 2))
    #expect(wide.isTruncated)
    #expect(wide.fields.map(\.path) == ["a", "b"])
}

@Test("empty samples and helpers behave", .spec("SCH-01"))
func schemaEmpty() {
    let empty = SchemaInference.infer(from: [])
    #expect(empty == CollectionSchema.empty)
    #expect(empty.fields.isEmpty && empty.sampleSize == 0)
    let blank = SchemaInference.infer(from: [[:], ["a": 1]])
    #expect(blank["a"]?.presence == 0.5)
    #expect(FieldSchema(path: "x", components: [], documentCount: 0, presence: 0, types: []).name == "x")
    #expect(FieldSchema(path: "x", components: ["x"], documentCount: 0, presence: 0, types: []).dominantType == nil)
    let rare = FieldSchema(
        path: "x", components: ["x"], documentCount: 1, presence: 1,
        types: [
            TypeFrequency(type: .string, count: 999, fraction: 0.999),
            TypeFrequency(type: .null, count: 1, fraction: 0.001),
        ])
    #expect(rare.typeSummary == "string 100% · null <1%")
}

@Test("sampling asks the client for $sample documents and infers from them", .spec("SCH-01"))
func schemaSampling() async throws {
    let ns = MongoNamespace(database: "qa_shop", collection: "users")
    let connector = ScriptedDatabaseConnector()
    let client = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let schema = try await SchemaInference.sample(ns, using: client, size: 50)
    #expect(connector.calls.samples == [ScriptedDatabaseConnector.SampleCall(size: 50, namespace: ns)])
    #expect(schema.sampleSize == 50)
    #expect(schema.fields.first?.path == "_id")
    #expect(schema["profile.age"]?.dominantType == .int32)
    #expect(schema["plan"]?.enumValues?.count == 4)
    #expect(schema["legacyField"]?.presence == 0.1)

    connector.failSample(with: FakeError("sample"))
    await #expect(throws: FakeError.self) { try await SchemaInference.sample(ns, using: client) }
    #expect(connector.calls.samples.last?.size == SchemaInference.defaultSampleSize)
}

@Test("the in-memory client samples deterministically: the first N documents", .spec("SCH-01"))
func inMemorySample() async throws {
    let client = try await InMemoryDatabaseConnector().connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let ns = MongoNamespace(database: "qa_shop", collection: "orders")
    let docs = try await client.sample(3, in: ns)
    #expect(docs == Array(SampleData.documents[ns]!.prefix(3)))
    #expect(try await client.sample(-1, in: ns).isEmpty)
    #expect(try await client.sample(5, in: MongoNamespace(database: "x", collection: "y")).isEmpty)
    #expect(try await client.sample(10_000, in: ns).count == 240)
}

@Test("1,000 documents × 100 fields infer quickly", .spec("SCH-01"))
func schemaPerformance() throws {
    let documents: [BSONDocument] = try (0..<1_000).map { i in
        try BSONDocument(
            (0..<100).map { f -> (String, BSONValue) in
                switch f % 5 {
                case 0: ("f\(f)", .int32(Int32(i % 7)))
                case 1: ("f\(f)", .string("value \(i)"))
                case 2: ("f\(f)", .document(["a": .int64(Int64(i)), "b": "x"]))
                case 3: ("f\(f)", .array(BSONDocument(array: [.int32(1), .string("t\(i % 3)")])))
                default: ("f\(f)", .date(Int64(i) * 1_000))
                }
            })
    }
    let clock = ContinuousClock()
    var schema = CollectionSchema.empty
    let elapsed = clock.measure { schema = SchemaInference.infer(from: documents) }
    #expect(schema.fields.count == 140)
    #expect(schema["f0"]?.enumValues?.count == 7)
    #expect(schema["f1"]?.enumValues == nil)
    // Generous bound for debug builds on CI; release builds are far faster.
    #expect(elapsed < .seconds(5), "inference took \(elapsed)")
}
