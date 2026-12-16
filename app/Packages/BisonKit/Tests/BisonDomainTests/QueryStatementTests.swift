import BSONCore
import BisonDomain
import Foundation
import SuiteTestSupport
import Testing

private func parse(_ text: String) throws -> QueryStatement { try QueryStatementParser.parse(text) }

@Test("a bare document is a filter and a bare array a pipeline, both on the chosen collection", .spec("QRY-09"))
func bareForms() throws {
    #expect(try parse(#"{ status: "paid" }"#) == .find(collection: nil, FindParts(filter: ["status": "paid"])))
    #expect(try parse("  // all\n{}") == .find(collection: nil, FindParts()))
    #expect(
        try parse(#"[{ $match: { a: 1 } }, { $limit: 5 }]"#)
            == .aggregate(collection: nil, pipeline: [["$match": ["a": 1]], ["$limit": 5]]))
    #expect(try parse("") == .find(collection: nil, FindParts()))
}

@Test("mongosh find with its chain: projection, sort, skip, limit and collation", .spec("QRY-09"))
func findChains() throws {
    let statement = try parse(
        """
        db.orders.find({ total: { $gt: NumberDecimal("10.5") } }, { total: 1 })
          .sort({ createdAt: -1 })
          .skip(20)
          .limit(10)
          .collation({ locale: "en" });
        """)
    var expected = FindParts(filter: ["total": ["$gt": .decimal128(Decimal128("10.5")!)]])
    expected.projection = ["total": 1]
    expected.sort = ["createdAt": -1]
    expected.skip = 20
    expected.limit = 10
    expected.collation = ["locale": "en"]
    #expect(statement == .find(collection: "orders", expected))
    #expect(
        try parse("db.orders.find().projection({ a: 0 })")
            == .find(collection: "orders", FindParts(projection: ["a": 0])))
    #expect(
        try parse("db.orders.findOne({ a: 1 })") == .find(collection: "orders", FindParts(filter: ["a": 1], limit: 1)))
    // batchSize and comment change how results travel, not which come back.
    #expect(try parse("db.orders.find().batchSize(10).comment('x')") == .find(collection: "orders", FindParts()))
}

@Test("limit(0) means no limit, as in mongosh; findOne still reads one document", .spec("QRY-09"))
func limitZeroIsNoLimit() throws {
    #expect(try parse("db.orders.find().limit(0)") == .find(collection: "orders", FindParts()))
    #expect(try parse("db.orders.find().limit(0).skip(2)") == .find(collection: "orders", FindParts(skip: 2)))
    #expect(
        try parse("db.orders.findOne({ a: 1 }).limit(0)")
            == .find(collection: "orders", FindParts(filter: ["a": 1], limit: 1)))
}

@Test(
    "options Tallhorn can't honour are refused with a reason, never dropped", .spec("QRY-09"),
    arguments: [
        ("db.orders.find().maxTimeMS(500)", "maxTimeMS() isn't supported"),
        ("db.orders.find().hint({ a: 1 })", "hint() isn't supported"),
        ("db.orders.find().allowDiskUse()", "allowDiskUse() isn't supported"),
        ("db.orders.find().sort({ a: 1 }).allowDiskUse(true)", "allowDiskUse() isn't supported"),
        ("db.orders.aggregate([{ $sort: { a: 1 } }], { allowDiskUse: true })", "allowDiskUse"),
        ("db.orders.aggregate([], { maxTimeMS: 5, hint: 'a_1' })", "maxTimeMS, hint"),
        ("db.orders.aggregate([], 5)", "options must be a document"),
        ("db.orders.aggregate([], {}, {})", "at most 2"),
        ("db.orders.find({}, {}, { limit: 5 })", "limit"),
        ("db.orders.findOne({}, {}, { sort: { a: 1 } })", "sort"),
        ("db.orders.countDocuments({}, { limit: 5 })", "limit"),
        ("db.orders.distinct('status', {}, { collation: { locale: 'fr' } })", "collation"),
        ("db.orders.countDocuments({}, {}, {})", "at most 2"),
    ])
func unhonouredOptionsRefused(text: String, fragment: String) {
    let error = #expect(throws: QueryStatementError.self) { try parse(text) }
    #expect(error?.message.contains(fragment) == true, "\(text): \(error?.message ?? "")")
}

@Test("options that don't change the results are accepted", .spec("QRY-09"))
func harmlessOptionsAccepted() throws {
    #expect(
        try parse("db.orders.aggregate([{ $limit: 1 }], { batchSize: 10, comment: 'x' })")
            == .aggregate(collection: "orders", pipeline: [["$limit": 1]]))
    #expect(try parse("db.orders.aggregate([], {})") == .aggregate(collection: "orders", pipeline: []))
    #expect(try parse("db.orders.find({}, {}, {})") == .find(collection: "orders", FindParts(projection: [:])))
    #expect(try parse("db.orders.countDocuments({ a: 1 }, {})") == .count(collection: "orders", filter: ["a": 1]))
}

@Test("whitespace and comments around the method don't end up in the collection name", .spec("QRY-09"))
func headFromTokens() throws {
    let expected = QueryStatement.find(collection: "orders", FindParts(filter: ["a": 1]))
    #expect(try parse("db.orders\n  .find({ a: 1 })") == expected)
    #expect(try parse("db.orders // all of them\n  .find({ a: 1 })") == expected)
    #expect(try parse("db . orders . find ({ a: 1 })") == expected)
    #expect(try parse("db.orders /* why */ .find /* now */ ({ a: 1 })") == expected)
    #expect(try parse("db['orders']\n  .find({ a: 1 })") == expected)
    #expect(try parse("db.getCollection('orders')\n  .find({ a: 1 })") == expected)
    var sorted = FindParts(filter: ["a": 1])
    sorted.sort = ["b": -1]
    #expect(
        try parse("db.orders.find({ a: 1 }) // newest first\n  .sort({ b: -1 })")
            == .find(collection: "orders", sorted))
    #expect(try parse("db.system.profile\n.find()") == .find(collection: "system.profile", FindParts()))
}

@Test("a comment before a statement or after its last parenthesis doesn't stop it parsing", .spec("QRY-09"))
func commentsAroundStatement() throws {
    let expected = QueryStatement.find(collection: "orders", FindParts(filter: ["a": 1]))
    #expect(try parse("// paid orders\ndb.orders.find({ a: 1 })") == expected)
    #expect(try parse("/* note */ db.orders.find({ a: 1 })") == expected)
    #expect(try parse("db.orders.find({ a: 1 }) // done") == expected)
    #expect(try parse("db.orders.find({ a: 1 }); // done") == expected)
    #expect(try parse("db.orders.find({ a: 1 }) /* a */ ; /* b */") == expected)
    #expect(
        try parse("// count\ndb.orders.countDocuments({}) // all") == .count(collection: "orders", filter: [:]))
    // A comment alone after the collection still asks for a method, not "start with db.".
    let error = #expect(throws: QueryStatementError.self) { try parse("// which?\ndb.orders") }
    #expect(error?.message.contains("method") == true)
    let extra = #expect(throws: QueryStatementError.self) { try parse("db.orders.find() // x\n;;") }
    #expect(extra?.message.contains("one statement") == true)
}

@Test("collection names with dots and getCollection", .spec("QRY-09"))
func collectionNames() throws {
    #expect(try parse("db.system.profile.find()") == .find(collection: "system.profile", FindParts()))
    #expect(try parse(#"db.getCollection("my coll").find()"#) == .find(collection: "my coll", FindParts()))
    #expect(try parse("db['weird-name'].find()") == .find(collection: "weird-name", FindParts()))
}

@Test("aggregate, countDocuments and distinct", .spec("QRY-09"))
func otherReads() throws {
    #expect(
        try parse("db.orders.aggregate([{ $group: { _id: '$status' } }])")
            == .aggregate(collection: "orders", pipeline: [["$group": ["_id": "$status"]]]))
    #expect(try parse("db.orders.countDocuments({ a: 1 })") == .count(collection: "orders", filter: ["a": 1]))
    #expect(try parse("db.orders.countDocuments()") == .count(collection: "orders", filter: [:]))
    #expect(
        try parse("db.orders.distinct('status', { a: 1 })")
            == .distinct(collection: "orders", field: "status", filter: ["a": 1]))
    // Strings and regexes containing parentheses or dots don't confuse the chain.
    #expect(
        try parse(#"db.orders.find({ note: "a).b(", r: /x\)y/i })"#)
            == .find(
                collection: "orders",
                FindParts(filter: ["note": "a).b(", "r": .regex(BSONRegex(pattern: "x\\)y", options: "i"))])))
}

@Test(
    "single statements only read: writes and unknown methods explain themselves", .spec("QRY-09"),
    arguments: [
        ("db.orders.insertOne({ a: 1 })", "insertOne() writes data"),
        ("db.orders.deleteMany({})", "deleteMany() writes data"),
        ("db.orders.drop()", "drop() writes data"),
        ("db.orders.find().deleteMany()", "deleteMany() writes data"),
        ("db.orders.find().forEach(printjson)", "isn't supported"),
        ("db.orders.explain()", "isn't supported"),
        ("show collections", "Start with db."),
        ("db.orders.find({ a: 1 }", "never closed"),
        ("db.orders.find({ a: })", "filter"),
        ("db.orders.find().limit('x')", "number"),
        ("db.orders.find() db.x.find()", "one statement"),
        ("db.orders", "method"),
        ("db.orders.aggregate([1])", "stage"),
        ("db.orders.distinct()", "field name"),
    ])
func refusals(text: String, fragment: String) {
    let error = #expect(throws: QueryStatementError.self) { try parse(text) }
    #expect(error?.message.contains(fragment) == true, "\(text): \(error?.message ?? "")")
}

@Test("the refusal of a write doesn't claim the Query Builder only reads (it confirms writes)", .spec("QRY-09"))
func writeRefusalWording() {
    // Dashboards and agents see this text; the Query Builder runs such text as a script and asks first.
    let error = #expect(throws: QueryStatementError.self) { try parse("db.orders.updateOne({}, { $set: { a: 1 } })") }
    #expect(error?.message.contains("Query Builder") == false)
    #expect(error?.message.contains("only reads") == false)
}

@Test("pipelines with write stages are recognised so the builder can refuse them", .spec("QRY-09"))
func writeStagesFlagged() throws {
    let statement = try parse(#"db.orders.aggregate([{ $match: {} }, { $out: "copy" }])"#)
    #expect(statement.writesData)
    #expect(!(try parse("db.orders.find()")).writesData)
}

@Test("statements render back as mongosh text for a given collection", .spec("QRY-09"))
func rendering() throws {
    var parts = FindParts(filter: ["a": 1])
    parts.sort = ["b": -1]
    parts.limit = 5
    #expect(
        QueryStatement.find(collection: nil, parts).rendered(collection: "orders")
            == "db.orders.find({ a: 1 }).sort({ b: -1 }).limit(5)")
    #expect(
        QueryStatement.count(collection: nil, filter: [:]).rendered(collection: "my coll")
            == #"db.getCollection("my coll").countDocuments({})"#)
    #expect(
        QueryStatement.aggregate(collection: "o", pipeline: [["$limit": 1]]).rendered(collection: "x")
            == "db.o.aggregate([{ $limit: 1 }])")
    #expect(
        QueryStatement.distinct(collection: nil, field: "s", filter: [:]).rendered(collection: "o")
            == #"db.o.distinct("s", {})"#)
}

// The Saved Queries list showed nothing while the editor held a write: only `parse` named the collection, and it
// refuses writes.
@Test("a statement names its collection whatever it calls; other text names none", .spec("QRY-05"))
func namedCollection() {
    #expect(QueryStatementParser.namedCollection(in: "db.orders.deleteMany({})") == "orders")
    #expect(QueryStatementParser.namedCollection(in: "db.orders.find({ a: 1 }).sort({ b: 1 })") == "orders")
    #expect(
        QueryStatementParser.namedCollection(in: #"db.getCollection("order items").insertOne({})"#) == "order items")
    #expect(QueryStatementParser.namedCollection(in: "// tidy up\ndb['a.b'].drop();") == "a.b")
    #expect(QueryStatementParser.namedCollection(in: "{ status: 'paid' }") == nil)
    #expect(QueryStatementParser.namedCollection(in: "[{ $limit: 1 }]") == nil)
    #expect(QueryStatementParser.namedCollection(in: "db.a.find({})\ndb.b.find({})") == nil)
    #expect(QueryStatementParser.namedCollection(in: "const n = 1") == nil)
    #expect(QueryStatementParser.namedCollection(in: "") == nil)
}
