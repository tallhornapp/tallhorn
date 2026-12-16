import BSONCore
import BisonDomain
import Foundation
import SuiteTestSupport
import Testing

/// Stands in for libbson's EJSON writer (the feature layer passes the real one).
private let json: CSVFlattener.JSONRenderer = { "JSON(\(ShellSyntax.render($0, style: .compact)))" }

private func flattener(_ columns: [String], header: Bool = true) -> CSVFlattener {
    CSVFlattener(columns: columns, includesHeader: header, renderJSON: json)
}

private func cell(_ value: BSONValue) -> String { flattener([]).cell(value) }

@Test("fields with commas, quotes, CR or LF are quoted and inner quotes doubled (RFC 4180)", .spec("IO-01"))
func quoting() {
    #expect(CSVFlattener.field("plain text") == "plain text")
    #expect(CSVFlattener.field("") == "")
    #expect(CSVFlattener.field("a,b") == "\"a,b\"")
    #expect(CSVFlattener.field("say \"hi\"") == "\"say \"\"hi\"\"\"")
    #expect(CSVFlattener.field("line\nbreak") == "\"line\nbreak\"")
    #expect(CSVFlattener.field("carriage\rreturn") == "\"carriage\rreturn\"")
    #expect(CSVFlattener.field("crlf\r\n") == "\"crlf\r\n\"")
    #expect(CSVFlattener.field("  spaces and ; semicolons ") == "  spaces and ; semicolons ")
    #expect(CSVFlattener.field("émoji 🦬, ok") == "\"émoji 🦬, ok\"")
}

@Test("numbers are written exactly: every Int64 digit, canonical Decimal128, shortest doubles", .spec("IO-01"))
func numbers() throws {
    #expect(cell(.int32(-42)) == "-42")
    #expect(cell(.int64(9_007_199_254_740_993)) == "9007199254740993")
    #expect(cell(.int64(.min)) == "-9223372036854775808")
    #expect(cell(.decimal128(try #require(Decimal128("1.10")))) == "1.10")
    #expect(
        cell(.decimal128(try #require(Decimal128("12345678901234567890.123456789"))))
            == "12345678901234567890.123456789")
    #expect(cell(.double(0.1)) == "0.1")
    #expect(cell(.double(5)) == "5.0")
    #expect(cell(.double(1e300)) == "1e+300")
    #expect(cell(.double(-0.0)) == "-0.0")
    #expect(cell(.double(.nan)) == "NaN")
    #expect(cell(.double(.infinity)) == "Infinity")
    #expect(cell(.double(-.infinity)) == "-Infinity")
    #expect(Double(cell(.double(0.1 + 0.2))) == 0.1 + 0.2)
}

@Test("dates are ISO-8601 UTC with milliseconds; out-of-range dates keep their epoch milliseconds", .spec("IO-01"))
func dates() {
    #expect(cell(.date(1_727_526_300_123)) == "2024-09-28T12:25:00.123Z")
    #expect(cell(.date(0)) == "1970-01-01T00:00:00.000Z")
    #expect(cell(.date(-1)) == "1969-12-31T23:59:59.999Z")
    #expect(cell(.date(253_402_300_800_000)) == "253402300800000")
    #expect(cell(.date(.min)) == "-9223372036854775808")
}

@Test("scalars: strings raw, ObjectId hex, booleans, null and undefined empty, binary base64", .spec("IO-01"))
func scalars() throws {
    let id = try #require(ObjectId(hex: "65f1c0ffee0123456789abcd"))
    #expect(cell(.string("a,\"b\"")) == "a,\"b\"")
    #expect(cell(.symbol("sym")) == "sym")
    #expect(cell(.code("function() {}")) == "function() {}")
    #expect(cell(.objectId(id)) == "65f1c0ffee0123456789abcd")
    #expect(cell(.bool(true)) == "true")
    #expect(cell(.bool(false)) == "false")
    #expect(cell(.null) == "")
    #expect(cell(.undefined) == "")
    #expect(cell(.binary(BSONBinary(subtype: 0, data: [0, 1, 2, 250, 255]))) == "AAEC+v8=")
    #expect(
        cell(.binary(BSONBinary(subtype: BSONBinary.uuid, data: Array(repeating: 7, count: 16))))
            == "BwcHBwcHBwcHBwcHBwcHBw==")
}

@Test("arrays, sub-documents and exotic types are written as JSON from the supplied renderer", .spec("IO-01"))
func nested() {
    #expect(cell(.array(BSONDocument(array: [1, "x"]))) == "JSON([ 1, \"x\" ])")
    #expect(cell(.document(["a": 1])) == "JSON({ a: 1 })")
    for value: BSONValue in [
        .regex(BSONRegex(pattern: "^a", options: "i")), .timestamp(BSONTimestamp(t: 1, i: 2)), .minKey, .maxKey,
        .codeWithScope(code: "x", scope: [:]),
        .dbPointer(namespace: "db.c", id: ObjectId.generate(at: Date(timeIntervalSince1970: 0))),
    ] {
        #expect(cell(value).hasPrefix("JSON("))
    }
}

@Test(
    "rows follow the column order, flatten dotted paths, leave missing fields empty and quote as needed", .spec("IO-01")
)
func rows() {
    let csv = flattener(["_id", "name", "address.city", "tags", "tags.0", "missing.deep", "note"])
    let documents: [BSONDocument] = [
        [
            "_id": 1, "name": "Ada, Countess", "address": ["city": "London", "zip": "N1"],
            "tags": .array(BSONDocument(array: ["a", "b"])), "note": "said \"hi\"\nthen left",
        ],
        ["_id": 2, "name": .null, "address": "not a document"],
        ["name": "no id"],
    ]
    #expect(csv.header == "_id,name,address.city,tags,tags.0,missing.deep,note\r\n")
    #expect(
        csv.rows(documents)
            == "1,\"Ada, Countess\",London,\"JSON([ \"\"a\"\", \"\"b\"\" ])\",,,\"said \"\"hi\"\"\nthen left\"\r\n"
            + "2,,,,,,\r\n"
            + ",no id,,,,,\r\n")
    #expect(flattener(["a"], header: false).header == "")
    #expect(flattener(["a,b"]).header == "\"a,b\"\r\n")
    #expect(csv.rows([]) == "")
}

@Test(
    "column discovery: union of dotted leaf paths in first-seen order, _id first, arrays not expanded", .spec("IO-01"))
func discovery() {
    let documents: [BSONDocument] = [
        ["name": "a", "_id": 1, "address": ["city": "x", "geo": ["lat": 1.5, "lng": 2.5]]],
        ["tags": .array(BSONDocument(array: [.document(["k": 1])])), "address": ["zip": "z"], "empty": [:]],
        ["name": "b", "extra": true],
    ]
    #expect(
        CSVFlattener.discoverColumns(in: documents) == [
            "_id", "name", "address.city", "address.geo.lat", "address.geo.lng", "tags", "address.zip", "empty",
            "extra",
        ])
    #expect(
        CSVFlattener.discoverColumns(in: [["x": 1, "_id": ["a": 1, "b": 2]]]) == ["_id.a", "_id.b", "x"])
    #expect(CSVFlattener.discoverColumns(in: []).isEmpty)
    #expect(CSVFlattener.discoverColumns(in: [["a": 1, "b": 2, "c": 3]], limit: 2) == ["a", "b"])
}

@Test(
    "text a spreadsheet would run as a formula gets a leading quote, in cells and headers", .spec("IO-01"),
    arguments: ["=1+1", "+1", "-x", "@a", "\tx", "\rx", "=HYPERLINK(\"https://x\")"])
func formulasAreDefused(text: String) {
    let csv = flattener([text, "n"])
    let document = try? BSONDocument([(text, .string(text)), ("n", .int64(-5))])
    let row = csv.row(document ?? [:])
    #expect(row.hasPrefix(CSVFlattener.field("'" + text) + ","))
    #expect(row.hasSuffix(",-5"))  // numbers stay numbers
    #expect(csv.header.hasPrefix(CSVFlattener.field("'" + text)))
    let raw = CSVFlattener(columns: [text], includesHeader: true, defusesFormulas: false, renderJSON: json)
    #expect(raw.row(document ?? [:]) == CSVFlattener.field(text))
}

@Test("safe text isn't changed")
func plainTextUnchanged() {
    #expect(CSVFlattener.defused("hello") == "hello")
    #expect(CSVFlattener.defused("") == "")
    #expect(CSVFlattener.defused("a=1") == "a=1")
}

@Test("keys containing dots get their own column and keep their values", .spec("IO-01"))
func dottedKeys() throws {
    let document = try BSONDocument([("a.b", .int32(1)), ("a", .document(["b": .int32(2)])), ("c\\d", .int32(3))])
    let columns = CSVFlattener.discoverColumns(in: [document])
    #expect(columns == ["a\\.b", "a.b", "c\\\\d"])
    #expect(flattener(columns, header: false).row(document) == "1,2,3")
    #expect(CSVFlattener.components(of: "a\\.b.c") == ["a.b", "c"])
    #expect(CSVFlattener.path(["x.y", "z"]) == "x\\.y.z")
}
