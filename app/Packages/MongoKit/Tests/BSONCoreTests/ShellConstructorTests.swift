import BSONCore
import Foundation
import SuiteTestSupport
import Testing

private let fixedId = ObjectId(hex: "650000000000000000000001")!
private let parser = ShellParser(
    options: ShellParser.Options(now: { 1_790_000_000_123 }, makeObjectId: { fixedId }, makeUUID: { Array(0..<16) }))

private func value(_ text: String) throws -> BSONValue { try parser.parseValue(text) }

private func parseError(_ text: String) -> ShellParseError? {
    do {
        _ = try parser.parseValue(text)
        return nil
    } catch {
        return error
    }
}

private func decimal(_ text: String) throws -> BSONValue { .decimal128(try #require(Decimal128(text))) }

// MARK: - Constructors

@Test("ObjectId accepts 24 hex characters with or without new; no argument generates one", .spec("QRY-01"))
func objectIdConstructor() throws {
    #expect(try value(#"ObjectId("650000000000000000000001")"#) == .objectId(fixedId))
    #expect(try value(#"new ObjectId('650000000000000000000001')"#) == .objectId(fixedId))
    #expect(try value(#"ObjectID("650000000000000000000001")"#) == .objectId(fixedId))
    #expect(try value("ObjectId()") == .objectId(fixedId))
    let bad = try #require(parseError(#"{ _id: ObjectId("123") }"#))
    #expect(bad.message == "Invalid ObjectId: must be 24 hex characters")
    #expect(bad.range == 16..<21)
    #expect(parseError("ObjectId(1)")?.message == "ObjectId expects a 24-character hex string")
    #expect(parseError("ObjectId('a', 'b')")?.message == "ObjectId expects a 24-character hex string")
    guard case .objectId = try ShellParser().parseValue("ObjectId()") else {
        Issue.record("default options generate an ObjectId")
        return
    }
}

@Test("ISODate and Date keep exact milliseconds and apply offsets", .spec("QRY-01"))
func dateConstructors() throws {
    let base: Int64 = 1_790_000_000_123  // 2026-09-21T14:13:20.123Z
    let cases: [(String, Int64)] = [
        (#"ISODate("2026-09-21T14:13:20.123Z")"#, base),
        (#"new Date("2026-09-21T14:13:20.123Z")"#, base),
        (#"Date("2026-09-21T14:13:20.123+00:00")"#, base),
        (#"ISODate("2026-09-21T16:13:20.123+02:00")"#, base),
        (#"ISODate("2026-09-21T09:43:20.123-0430")"#, base),
        (#"ISODate("2026-09-21T16:13:20.123+02")"#, base),
        (#"ISODate("2026-09-21 14:13:20.123")"#, base),
        (#"ISODate("2026-09-21t14:13:20.123z")"#, base),
        (#"ISODate("20260921T141320.123Z")"#, base),
        (#"ISODate("2026-09-21T14:13:20.1239999Z")"#, base),
        (#"ISODate("2026-09-21T14:13:20,123Z")"#, base),
        (#"ISODate("2026-09-21T14:13:20.1Z")"#, base - 23),
        (#"ISODate("2026-09-21T14:13:20Z")"#, base - 123),
        (#"ISODate("2026-09-21T14:13Z")"#, base - 20_123),
        (#"ISODate("2026-09-21")"#, 1_790_000_000_123 - 51_200_123),
        (#"ISODate("2026-09")"#, 1_788_220_800_000),
        (#"ISODate("2026")"#, 1_767_225_600_000),
        (#"ISODate("1970-01-01T00:00:00.000Z")"#, 0),
        (#"ISODate("1969-12-31T23:59:59.999Z")"#, -1),
        (#"ISODate("2024-02-29")"#, 1_709_164_800_000),
        (#"ISODate("2000-02-29")"#, 951_782_400_000),
        (#"ISODate("0000-01-01T00:00:00Z")"#, -62_167_219_200_000),
        (#"ISODate("+275760-09-13T00:00:00Z")"#, 8_640_000_000_000_000),
        (#"ISODate("-000001-01-01T00:00:00Z")"#, -62_198_755_200_000),
        ("new Date(0)", 0), ("Date(1790000000123)", base), ("new Date(-5)", -5),
        ("new Date(1.9)", 1), ("new Date(-1.9)", -1), ("new Date(9223372036854775807)", .max),
        (#"new Date(ISODate("2026-09-21T14:13:20.123Z"))"#, base),
        ("ISODate()", base), ("new Date()", base),
    ]
    for (text, ms) in cases {
        #expect(try value(text) == .date(ms), "\(text)")
    }
}

@Test("invalid dates are rejected with a hint", .spec("QRY-01"))
func dateErrors() throws {
    let invalid = [
        "2026-13-01", "2026-02-30", "2023-02-29", "1900-02-29", "2026-09-21T24:00Z", "2026-09-21T10:60Z",
        "2026-09-21T10:00:60Z", "2026-09-21T10:00+24:00", "2026-09-21T10:00+05:60", "2026-09-21T10:00:00.Z",
        "2026-09-21X10:00", "26-09-21", "-000000-01-01", "+2026-01-01", "2026-09-21T10", "2026-09-21T10:00 junk",
        "2026-9-1", "2026-00-10", "", "2026-09-21T1000:00",
    ]
    for text in invalid {
        let error = try #require(parseError("ISODate(\"\(text)\")"), "\(text)")
        #expect(error.message.hasPrefix("Invalid date"), "\(text)")
    }
    #expect(parseError("new Date(2020, 1, 1)")?.message.contains("several arguments") == true)
    #expect(parseError("new Date(true)")?.message == "Date expects an ISO-8601 string or milliseconds")
    #expect(parseError("new Date(NaN)")?.message == "Date expects an ISO-8601 string or milliseconds")
    #expect(parseError("new Date(1e300)")?.message == "Date expects an ISO-8601 string or milliseconds")
}

@Test("NumberLong, NumberInt, NumberDecimal and Double produce exact types", .spec("QRY-01"))
func numericConstructors() throws {
    let cases: [(String, BSONValue)] = [
        (#"NumberLong("9223372036854775807")"#, .int64(.max)), ("NumberLong(5)", .int64(5)),
        ("Long(-5)", .int64(-5)), ("new NumberLong('9007199254740993')", .int64(9_007_199_254_740_993)),
        ("NumberLong(9007199254740993)", .int64(9_007_199_254_740_993)), ("NumberLong(5.0)", .int64(5)),
        ("NumberLong()", .int64(0)),
        ("NumberInt(5)", .int32(5)), (#"NumberInt("-12")"#, .int32(-12)), ("Int32(2147483647)", .int32(.max)),
        ("NumberInt()", .int32(0)),
        (#"NumberDecimal("1.10")"#, try decimal("1.10")), ("NumberDecimal(1.10)", try decimal("1.10")),
        ("Decimal128('-0')", try decimal("-0")), ("NumberDecimal(-1e3)", try decimal("-1E+3")),
        ("NumberDecimal(0x10)", try decimal("16")), ("NumberDecimal(Infinity)", try decimal("Infinity")),
        ("NumberDecimal(-Infinity)", try decimal("-Infinity")), ("NumberDecimal(NaN)", try decimal("NaN")),
        ("NumberDecimal(12345678901234567890)", try decimal("12345678901234567890")),
        ("NumberDecimal(5n)", try decimal("5")), ("NumberDecimal()", try decimal("0")),
        ("NumberDecimal(-0)", try decimal("-0")),
        ("Double(1)", .double(1)), ("Double(-0)", .double(-0.0)), ("Double(1.5)", .double(1.5)),
        ("Double(9007199254740993)", .double(9_007_199_254_740_992)), (#"Double("2.5")"#, .double(2.5)),
        (#"Double("-Infinity")"#, .double(-.infinity)), (#"Double("1e3")"#, .double(1000)),
    ]
    for (text, expected) in cases {
        let parsed = try value(text)
        #expect(parsed == expected, "\(text)")
        #expect(parsed.typeName == expected.typeName, "\(text)")
    }
    let errors: [(String, String)] = [
        ("NumberLong('abc')", "NumberLong expects an integer in the int64 range"),
        ("NumberLong(1.5)", "NumberLong expects an integer in the int64 range"),
        ("NumberLong(9223372036854775808)", "NumberLong expects an integer in the int64 range"),
        ("NumberLong(1, 2)", "NumberLong expects an integer or a string such as \"123\""),
        ("NumberInt(2147483648)", "NumberInt expects an integer between -2147483648 and 2147483647"),
        ("NumberInt(1, 2)", "NumberInt expects an integer or a string such as \"123\""),
        (#"NumberDecimal("1.2.3")"#, "Invalid decimal: expected a number with at most 34 significant digits"),
        ("NumberDecimal(true)", "Invalid decimal: expected a number with at most 34 significant digits"),
        (
            #"NumberDecimal("1234567890123456789012345678901234567")"#,
            "Invalid decimal: expected a number with at most 34 significant digits"
        ),
        ("NumberDecimal(1, 2)", "NumberDecimal expects a decimal string such as \"1.10\""),
        ("Double()", "Double expects a number"), ("Double(true)", "Double expects a number"),
        (#"Double("0x10")"#, "Invalid double"), (#"Double("inf")"#, "Invalid double"),
        (#"Double("")"#, "Invalid double"),
    ]
    for (text, message) in errors {
        #expect(parseError(text)?.message == message, "\(text)")
    }
}

@Test("binary constructors: UUID, BinData, HexData, MD5", .spec("QRY-01"))
func binaryConstructors() throws {
    let uuidBytes: [UInt8] = [
        0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF,
    ]
    let uuid = BSONValue.binary(BSONBinary(subtype: 4, data: uuidBytes))
    #expect(try value(#"UUID("00112233-4455-6677-8899-aabbccddeeff")"#) == uuid)
    #expect(try value(#"UUID("00112233445566778899AABBCCDDEEFF")"#) == uuid)
    #expect(try value("UUID()") == .binary(BSONBinary(subtype: 4, data: Array(0..<16))))
    guard case .binary(let generated) = try ShellParser().parseValue("UUID()") else {
        Issue.record("UUID() should be binary")
        return
    }
    #expect(generated.subtype == 4 && generated.data.count == 16)
    #expect(try value(#"BinData(0, "/w==")"#) == .binary(BSONBinary(subtype: 0, data: [0xFF])))
    #expect(try value(#"BinData(128, "AAEC")"#) == .binary(BSONBinary(subtype: 128, data: [0, 1, 2])))
    #expect(try value(#"BinData(0, "AQ")"#) == .binary(BSONBinary(subtype: 0, data: [1])))
    #expect(try value(#"BinData(2, "")"#) == .binary(BSONBinary(subtype: 2, data: [])))
    #expect(try value(#"HexData(0, "00ff")"#) == .binary(BSONBinary(subtype: 0, data: [0, 0xFF])))
    #expect(
        try value(#"MD5("d41d8cd98f00b204e9800998ecf8427e")"#)
            == .binary(
                BSONBinary(
                    subtype: 5,
                    data: [
                        0xD4, 0x1D, 0x8C, 0xD9, 0x8F, 0x00, 0xB2, 0x04, 0xE9, 0x80, 0x09, 0x98, 0xEC, 0xF8, 0x42, 0x7E,
                    ])))
    let errors: [(String, String)] = [
        (#"UUID("xyz")"#, "Invalid UUID: expected 32 hex digits"),
        (#"UUID("0011-2233")"#, "Invalid UUID: expected 32 hex digits"),
        (#"UUID("00112233-4455-6677-8899-aabbccddeeZZ")"#, "Invalid UUID: expected 32 hex digits"),
        ("UUID(1)", "UUID expects a UUID string"),
        (#"BinData(256, "AA==")"#, "Binary subtype must be between 0 and 255"),
        (#"BinData(-1, "AA==")"#, "Binary subtype must be between 0 and 255"),
        (#"BinData(0, "!!!")"#, "Invalid base64 data"),
        ("BinData(0)", "BinData expects a subtype and a base64 string"),
        ("BinData(0, 1)", "BinData expects a subtype and a base64 string"),
        (#"HexData(0, "abc")"#, "Invalid hex data"), (#"HexData(0, "zz")"#, "Invalid hex data"),
        (#"MD5("00")"#, "Invalid MD5: must be 32 hex characters"),
    ]
    for (text, message) in errors {
        #expect(parseError(text)?.message == message, "\(text)")
    }
}

@Test("Timestamp, MinKey/MaxKey, RegExp, Code, DBRef, DBPointer", .spec("QRY-01"))
func otherConstructors() throws {
    #expect(try value("Timestamp(5, 6)") == .timestamp(BSONTimestamp(t: 5, i: 6)))
    #expect(try value("Timestamp({ t: 4294967295, i: 1 })") == .timestamp(BSONTimestamp(t: .max, i: 1)))
    #expect(try value("new Timestamp()") == .timestamp(BSONTimestamp(t: 0, i: 0)))
    #expect(try value("MinKey()") == .minKey)
    #expect(try value("new MaxKey()") == .maxKey)
    #expect(try value(#"RegExp("a/b", "i")"#) == .regex(BSONRegex(pattern: "a/b", options: "i")))
    #expect(try value(#"new RegExp("^x")"#) == .regex(BSONRegex(pattern: "^x", options: "")))
    #expect(try value(#"RegExp(/x/i)"#) == .regex(BSONRegex(pattern: "x", options: "i")))
    #expect(try value(#"RegExp(/x/i, "m")"#) == .regex(BSONRegex(pattern: "x", options: "m")))
    #expect(try value(#"BSONRegExp("x", "xi")"#) == .regex(BSONRegex(pattern: "x", options: "ix")))
    #expect(try value(#"Code("f()")"#) == .code("f()"))
    #expect(try value(#"Code("f", { a: 1 })"#) == .codeWithScope(code: "f", scope: ["a": 1]))
    #expect(
        try value(#"DBRef("users", ObjectId("650000000000000000000001"))"#)
            == .document(["$ref": "users", "$id": .objectId(fixedId)]))
    #expect(try value(#"DBRef("users", 5, "db")"#) == .document(["$ref": "users", "$id": 5, "$db": "db"]))
    #expect(
        try value(#"DBPointer("d.c", ObjectId("650000000000000000000001"))"#)
            == .dbPointer(namespace: "d.c", id: fixedId))
    let errors: [(String, String)] = [
        ("Timestamp(-1, 0)", "Timestamp values must be integers between 0 and 4294967295"),
        ("Timestamp(1, 4294967296)", "Timestamp values must be integers between 0 and 4294967295"),
        ("Timestamp({ t: 1 })", "Timestamp expects (t, i) or { t: …, i: … }"),
        ("Timestamp({ t: 1, i: -1 })", "Timestamp values must be integers between 0 and 4294967295"),
        ("Timestamp(1, 2, 3)", "Timestamp expects (t, i) or { t: …, i: … }"),
        ("MinKey(1)", "MinKey expects no arguments"),
        ("RegExp()", "RegExp expects a pattern and flags"), ("RegExp(1)", "RegExp expects a pattern string"),
        (#"RegExp("x", 1)"#, "RegExp flags must be a string"),
        ("RegExp('a\\0')", "Regular expressions can't contain the NUL character"),
        ("Code()", "Code expects a code string and an optional scope document"),
        ("Code(1)", "Code expects a code string"), ("Code('f', 1)", "Code scope must be a document"),
        ("DBRef('c')", "DBRef expects a collection name, an id and an optional database name"),
        ("DBRef(1, 2)", "DBRef expects a collection name"), ("DBRef('c', 2, 3)", "DBRef expects a database name"),
        ("DBPointer('c', 1)", "DBPointer expects an ObjectId"),
        ("DBPointer('c')", "DBPointer expects a namespace string and an ObjectId"),
        ("ObjectId(,)", "Unexpected ','"), ("ObjectId(", "Expected ')'"),
        ("ObjectId('a' 'b')", "Expected ',' or ')' after an argument"),
    ]
    for (text, message) in errors {
        #expect(parseError(text)?.message == message, "\(text)")
    }
    #expect(try value("Timestamp(1, 2,)") == .timestamp(BSONTimestamp(t: 1, i: 2)))
    let whole = try #require(parseError("Timestamp(1, 2, 3)"))
    #expect(whole.range == 0..<18)
}

// MARK: - Extended JSON

@Test("canonical and relaxed Extended JSON wrappers become typed values", .spec("QRY-01"))
func extendedJSONWrappers() throws {
    let cases: [(String, BSONValue)] = [
        (#"{"$oid": "650000000000000000000001"}"#, .objectId(fixedId)),
        (#"{"$date": "2026-09-21T14:13:20.123Z"}"#, .date(1_790_000_000_123)),
        (#"{"$date": {"$numberLong": "-1"}}"#, .date(-1)), (#"{"$date": 5}"#, .date(5)),
        (#"{"$numberInt": "7"}"#, .int32(7)), (#"{"$numberLong": "7"}"#, .int64(7)),
        (#"{"$numberDouble": "1.5"}"#, .double(1.5)), (#"{"$numberDouble": "-0.0"}"#, .double(-0.0)),
        (#"{"$numberDouble": "Infinity"}"#, .double(.infinity)),
        (#"{"$numberDecimal": "1.10"}"#, try decimal("1.10")),
        (#"{"$binary": {"base64": "AAEC", "subType": "80"}}"#, .binary(BSONBinary(subtype: 0x80, data: [0, 1, 2]))),
        (#"{"$binary": "AAEC", "$type": "0"}"#, .binary(BSONBinary(subtype: 0, data: [0, 1, 2]))),
        (
            #"{"$uuid": "00112233-4455-6677-8899-aabbccddeeff"}"#,
            try value(#"UUID("00112233445566778899aabbccddeeff")"#)
        ),
        (#"{"$regularExpression": {"pattern": "a", "options": "i"}}"#, .regex(BSONRegex(pattern: "a", options: "i"))),
        (#"{"$timestamp": {"t": 5, "i": 6}}"#, .timestamp(BSONTimestamp(t: 5, i: 6))),
        (#"{"$minKey": 1}"#, .minKey), (#"{"$maxKey": 1}"#, .maxKey),
        (#"{"$code": "f()"}"#, .code("f()")),
        (#"{"$code": "f", "$scope": {"a": 1}}"#, .codeWithScope(code: "f", scope: ["a": 1])),
        (#"{"$symbol": "s"}"#, .symbol("s")), (#"{"$undefined": true}"#, .undefined),
        (
            #"{"$dbPointer": {"$ref": "d.c", "$id": {"$oid": "650000000000000000000001"}}}"#,
            .dbPointer(namespace: "d.c", id: fixedId)
        ),
    ]
    for (text, expected) in cases {
        #expect(try value(text) == expected, "\(text)")
    }
    // Query operators and ordinary documents stay documents.
    #expect(try value(#"{ $regex: "^a", $options: "i" }"#) == .document(["$regex": "^a", "$options": "i"]))
    #expect(try value(#"{ $gt: 5 }"#) == .document(["$gt": 5]))
    #expect(try value(#"{ $oid: "x", other: 1 }"#) == .document(["$oid": "x", "other": 1]))
    #expect(try value(#"{ a: 1, $oid: "x" }"#) == .document(["a": 1, "$oid": "x"]))
    #expect(try value(#"{ $in: [1], $nin: [2], $exists: true }"#).typeName == "object")
}

@Test("malformed Extended JSON wrappers are errors over the whole object", .spec("QRY-02"))
func extendedJSONErrors() throws {
    let cases: [(String, String)] = [
        (#"{"$oid": "zz"}"#, "Invalid $oid: must be 24 hex characters"), (#"{"$oid": 1}"#, "$oid expects a string"),
        (#"{"$date": "nope"}"#, "Invalid $date \"nope\""),
        (#"{"$date": true}"#, "$date expects an ISO-8601 string or { $numberLong: \"…\" }"),
        (#"{"$numberInt": "x"}"#, "Invalid $numberInt"), (#"{"$numberLong": "1.5"}"#, "Invalid $numberLong"),
        (#"{"$numberDouble": "abc"}"#, "Invalid $numberDouble"),
        (#"{"$numberDecimal": "x"}"#, "Invalid $numberDecimal"),
        (#"{"$binary": 1}"#, "$binary expects a document"),
        (#"{"$binary": {"base64": "AA=="}}"#, "$binary expects { base64: \"…\", subType: \"…\" }"),
        (#"{"$binary": "AA==", "$type": "zz"}"#, "Invalid binary subtype \"zz\": expected 1–2 hex digits"),
        (#"{"$binary": "AA==", "$type": "100"}"#, "Invalid binary subtype \"100\": expected 1–2 hex digits"),
        (#"{"$binary": "!!", "$type": "0"}"#, "Invalid base64 data"),
        (#"{"$uuid": "x"}"#, "Invalid $uuid"),
        (
            #"{"$regularExpression": {"pattern": 1, "options": ""}}"#,
            "$regularExpression expects { pattern: \"…\", options: \"…\" }"
        ),
        (#"{"$timestamp": {"t": -1, "i": 0}}"#, "$timestamp expects { t: …, i: … } with unsigned 32-bit integers"),
        (#"{"$minKey": 2}"#, "$minKey expects 1"), (#"{"$undefined": false}"#, "$undefined expects true"),
        (#"{"$code": "f", "$scope": 1}"#, "$scope expects a document"),
        (#"{"$dbPointer": {"$ref": "x"}}"#, "$dbPointer expects { $ref: \"…\", $id: { $oid: \"…\" } }"),
    ]
    for (text, message) in cases {
        let error = try #require(parseError(text), "\(text)")
        #expect(error.message == message, "\(text)")
        #expect(error.range == 0..<text.utf16.count, "\(text)")
    }
}

// MARK: - Round trip

@Test("ShellSyntax output parses back to the identical value", .spec("QRY-01"))
func roundTrip() throws {
    let values: [BSONValue] = [
        .int32(1), .int32(.min), .int64(1), .int64(.max), .int64(.min), .double(1), .double(1.5), .double(-0.0),
        .double(.infinity), .double(-.infinity), .double(1e20), .double(5e-324), .double(.greatestFiniteMagnitude),
        .double(0.1), .double(-123.456e-7), .double(12_345_678_901_234_567),
        try decimal("1.10"), try decimal("-0"), try decimal("NaN"), try decimal("1E+6144"),
        .string(""), .string("a\"b\\c\n\t\r\u{0}\u{1}\u{2028}\u{2029}'🦬名前"),
        .objectId(fixedId), .date(1_790_000_000_123), .date(-1), .date(.max), .date(.min),
        .date(-62_167_219_200_000), .date(253_402_300_799_999),
        .bool(true), .bool(false), .null, .undefined,
        .regex(BSONRegex(pattern: "a/b\\d", options: "imx")), .regex(BSONRegex(pattern: "", options: "")),
        .binary(BSONBinary(subtype: 4, data: Array(0..<16))), .binary(BSONBinary(subtype: 4, data: [1, 2])),
        .binary(BSONBinary(subtype: 0, data: [0xFF])), .binary(BSONBinary(subtype: 2, data: [])),
        .binary(BSONBinary(subtype: 0x80, data: Array(0..<50))),
        .timestamp(BSONTimestamp(t: 5, i: 6)), .timestamp(BSONTimestamp(t: .max, i: .max)),
        .code("f()"), .codeWithScope(code: "f", scope: ["a": 1, "b": .document(["c": .int64(2)])]),
        .minKey, .maxKey, .dbPointer(namespace: "d.c", id: fixedId), .symbol("s"), .symbol(""),
        .regex(BSONRegex(pattern: "a", options: "ilmsux")),
        .document([
            "_id": .objectId(fixedId), "with space": 2, "$op": 3, "ünï": 4, "9lives": 5, "a.b": 6, "": 7,
            "nested": .document(["a": .array(BSONDocument(array: [1, .int64(2), .double(3), .array(BSONDocument())]))]),
            "empty": .document([:]),
        ]),
        .array(BSONDocument(array: [.null, .document(["x": .decimal128(try #require(Decimal128("3.14")))])])),
    ]
    for original in values {
        for style in [ShellSyntax.Style.compact, .pretty(indent: 2)] {
            let text = ShellSyntax.render(original, style: style)
            let parsed = try parser.parseValue(text)
            #expect(parsed == original, "\(text)")
        }
    }
    guard case .double(let nan) = try parser.parseValue(ShellSyntax.render(BSONValue.double(.nan))) else {
        Issue.record("NaN should round-trip as a double")
        return
    }
    #expect(nan.isNaN)
    let doc: BSONDocument = ["a": 1, "b": .array(BSONDocument(array: ["x"]))]
    #expect(try parser.parseDocument(ShellSyntax.render(doc)) == doc)
}

@Test("symbols render as { $symbol: … } and come back as symbols, not strings")
func symbolRoundTrip() throws {
    #expect(ShellSyntax.render(BSONValue.symbol("s")) == #"{ $symbol: "s" }"#)
    #expect(try parser.parseValue(ShellSyntax.render(BSONValue.symbol("s"))) == .symbol("s"))
    let document: BSONDocument = ["sym": .symbol("a\"b"), "text": "s"]
    #expect(try parser.parseDocument(ShellSyntax.render(document)) == document)
}

@Test("RegExp and $regularExpression flags are validated and stored sorted", .spec("QRY-01"))
func regexConstructorFlags() throws {
    #expect(try value(#"RegExp("x", "mi")"#) == .regex(BSONRegex(pattern: "x", options: "im")))
    #expect(try value(#"new RegExp("x", "xusmli")"#) == .regex(BSONRegex(pattern: "x", options: "ilmsux")))
    #expect(try value(#"RegExp(/x/mi)"#) == .regex(BSONRegex(pattern: "x", options: "im")))
    #expect(try value(#"RegExp(/x/i, "sm")"#) == .regex(BSONRegex(pattern: "x", options: "ms")))
    #expect(
        try value(#"{"$regularExpression": {"pattern": "a", "options": "mi"}}"#)
            == .regex(BSONRegex(pattern: "a", options: "im")))
    let errors: [(String, String, Range<Int>?)] = [
        (#"RegExp("x", "g")"#, "Unsupported regex flag 'g'; MongoDB supports i, m, s, x, l and u", 12..<15),
        (#"BSONRegExp("x", "gz")"#, "Unsupported regex flag 'g'; MongoDB supports i, m, s, x, l and u", 16..<20),
        (#"RegExp("x", "ii")"#, "Duplicate regex flag 'i'", 12..<16),
        (
            #"{"$regularExpression": {"pattern": "a", "options": "y"}}"#,
            "Unsupported regex flag 'y'; MongoDB supports i, m, s, x, l and u", nil
        ),
        (#"{"$regularExpression": {"pattern": "a", "options": "mm"}}"#, "Duplicate regex flag 'm'", nil),
    ]
    for (text, message, range) in errors {
        let error = try #require(parseError(text), "\(text)")
        #expect(error.message == message, "\(text)")
        #expect(error.range == (range ?? 0..<text.utf16.count), "\(text)")
    }
}

@Test("default options stamp new Date() with the current time")
func defaultNow() throws {
    let before = Int64(Date().timeIntervalSince1970 * 1000) - 1
    guard case .date(let ms) = try ShellParser().parseValue("new Date()") else {
        Issue.record("new Date() should be a date")
        return
    }
    let after = Int64(Date().timeIntervalSince1970 * 1000) + 1
    #expect((before...after).contains(ms))
}
