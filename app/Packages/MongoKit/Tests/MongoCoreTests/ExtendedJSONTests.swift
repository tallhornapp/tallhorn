import BSONCore
import Foundation
import SuiteTestSupport
import Testing

@testable import MongoCore

private func sample() throws -> BSONDocument {
    try BSONDocument([
        ("_id", .objectId(ObjectId(hex: "64f1a2b3c4d5e6f708192a3b")!)),
        ("big", .int64(9_007_199_254_740_993)),
        ("small", .int32(-7)),
        ("price", .decimal128(Decimal128("12345678901234567890.1234567890")!)),
        ("when", .date(1_727_517_600_123)),
        ("name", .string("Zürich — 東京 🦬 \"quoted\"")),
        ("tags", .array(BSONDocument(array: [.string("a"), .double(3.5)]))),
    ])
}

@Test("canonical EJSON round-trips every value exactly", .spec("DOC-03"))
func canonicalRoundTrip() throws {
    let document = try sample()
    let json = ExtendedJSON.string(document, mode: .canonical)
    #expect(json.contains(#"{ "$numberLong" : "9007199254740993" }"#))
    #expect(json.contains(#""$numberDecimal" : "12345678901234567890.1234567890""#))
    #expect(try ExtendedJSON.document(from: json).bytes == document.bytes)
}

@Test("relaxed EJSON is readable and still round-trips", .spec("DOC-03"))
func relaxedRoundTrip() throws {
    let document = try sample()
    let json = ExtendedJSON.string(document)
    #expect(json.contains(#""small" : -7"#))
    #expect(json.contains(#""$date" : "2024-09-28T10:00:00.123Z""#))
    #expect(try ExtendedJSON.document(from: json).bytes == document.bytes)
}

@Test("previews can be truncated")
func truncation() throws {
    let json = ExtendedJSON.string(try sample(), maxLength: 20)
    #expect(json.utf8.count == 20)
    // Never inside a multi-byte character.
    #expect(ExtendedJSON.string(["é": 1], maxLength: 4) == #"{ ""#)
    #expect(ExtendedJSON.string(["d": 0.1], maxLength: 9) == #"{ "d" : 0"#)
}

// libbson prints doubles with %.20g: 0.1 became 0.10000000000000000555 in the JSON view, the raw editor, copies,
// exports and agent results. The text now uses Swift's shortest form, which libbson reads back to the same bits.
@Test(
    "doubles print in their shortest round-trip form in both modes", .spec("DOC-03"),
    arguments: [
        (0.1, "0.1"), (1, "1.0"), (-0.0, "-0.0"), (0, "0.0"), (-2.5, "-2.5"), (123.456, "123.456"),
        (0.30000000000000004, "0.30000000000000004"), (1e16, "1e+16"), (1e15, "1000000000000000.0"),
        (1e-7, "1e-07"), (5e-324, "5e-324"), (1.7976931348623157e308, "1.7976931348623157e+308"),
        (9_007_199_254_740_992, "9007199254740992.0"),
    ] as [(Double, String)])
func shortestDoubles(value: Double, text: String) throws {
    let document: BSONDocument = ["d": .double(value)]
    let relaxed = ExtendedJSON.string(document)
    let canonical = ExtendedJSON.string(document, mode: .canonical)
    #expect(relaxed == "{ \"d\" : \(text) }")
    #expect(canonical == "{ \"d\" : { \"$numberDouble\" : \"\(text)\" } }")
    #expect(try ExtendedJSON.document(from: relaxed).bytes == document.bytes)
    #expect(try ExtendedJSON.document(from: canonical).bytes == document.bytes)
}

@Test(
    "only real doubles are rewritten: nested, in arrays and scopes; numbers in strings stay as they are",
    .spec("DOC-03"))
func doublesInContext() throws {
    let document = try BSONDocument([
        (
            "a",
            .array(
                BSONDocument(array: [
                    .double(0.1), .int32(1), .int64(2), .string("0.10000000000000000555"),
                    .document(["b": .double(2.5)]), .array(BSONDocument(array: [.double(0.2)])),
                ]))
        ),
        ("c", .codeWithScope(code: "f(\"}\")", scope: ["s": .double(0.1)])),
        ("$numberDouble", .string("0.10000000000000000555")), ("q\"}", .string("\"{[0.5")),
        ("n", .double(.nan)), ("i", .double(-.infinity)), ("e", .document([:])), ("f", .array(BSONDocument())),
        ("dec", .decimal128(Decimal128("0.10000000000000000555")!)), ("t", .timestamp(BSONTimestamp(t: 1, i: 2))),
    ])
    #expect(
        ExtendedJSON.string(document)
            == #"{ "a" : [ 0.1, 1, 2, "0.10000000000000000555", { "b" : 2.5 }, [ 0.2 ] ], "c" : { "$code" : "f(\"}\")", "$scope" : { "s" : 0.1 } }, "$numberDouble" : "0.10000000000000000555", "q\"}" : "\"{[0.5", "n" : { "$numberDouble" : "NaN" }, "i" : { "$numberDouble" : "-Infinity" }, "e" : { }, "f" : [ ], "dec" : { "$numberDecimal" : "0.10000000000000000555" }, "t" : { "$timestamp" : { "t" : 1, "i" : 2 } } }"#
    )
    let canonical = ExtendedJSON.string(document, mode: .canonical)
    #expect(canonical.contains(#"[ { "$numberDouble" : "0.1" }, { "$numberInt" : "1" }"#))
    #expect(canonical.contains(#"{ "s" : { "$numberDouble" : "0.1" } }"#))
    #expect(canonical.contains(#""$numberDouble" : "0.10000000000000000555", "q\"}""#))
    let pipeline = BSONDocument(array: [.double(0.1), .document(["x": .double(0.2)])])
    #expect(ExtendedJSON.arrayString(pipeline) == #"[ 0.1, { "x" : 0.2 } ]"#)
    #expect(ExtendedJSON.arrayString(pipeline, mode: .canonical).hasPrefix(#"[ { "$numberDouble" : "0.1" }"#))
    #expect(ExtendedJSON.arrayString(BSONDocument(array: [])) == "[ ]")
}

@Test("arrays (pipelines) convert both ways")
func arrays() throws {
    let pipeline = BSONDocument(array: [.document(["$match": .document(["a": 1])]), .document(["$limit": .int64(5)])])
    let json = ExtendedJSON.arrayString(pipeline, mode: .canonical)
    #expect(json.hasPrefix("[ { \"$match\""))
    let parsed = try ExtendedJSON.array(from: json)
    #expect(BSONDocument(array: parsed).bytes == pipeline.bytes)
    #expect(ExtendedJSON.arrayString(pipeline).contains(#""$limit" : 5"#))
    #expect(throws: ExtendedJSON.Failure.self) { _ = try ExtendedJSON.array(from: #"{"not": "an array"}"#) }
}

@Test("text that doesn't line up with its document is left exactly as libbson wrote it")
func rewriteFallsBack() {
    let document: BSONDocument = ["d": 0.5, "a": .array(BSONDocument(array: [.document(["x": 1])]))]
    let mismatched = [
        #"{ d : 0.5 }"#, #"{ "d" : "0.5" }"#, #"{ "d" : 0.5, "a" : [ { "x" : 1 } ] "#, #"[ 0.5 ]"#, #"{ "d"  0.5 }"#,
        #"{ "d" : 0.5, "a" : [ { "x" : 1 "#, #"{ "d" : 0.5, "a" : [ "#, #"{ "d"#,
    ]
    for text in mismatched {
        #expect(ShortestDoubles(Array(text.utf8), mode: .relaxed).rewrite(.document(document)) == Array(text.utf8))
    }
    let id: BSONDocument = ["id": .objectId(ObjectId(hex: "64f1a2b3c4d5e6f708192a3b")!), "n": 1]
    for text in [#"{ "id" : { "$oid" : 1 "#, #"{ "id" : { "$oid" : "64f1"#, #"{ "id" : "#] {
        #expect(ShortestDoubles(Array(text.utf8), mode: .relaxed).rewrite(.document(id)) == Array(text.utf8))
    }
    let canonical = #"{ "d" : 0.5 }"#  // a relaxed number where the canonical wrapper should be
    #expect(
        ShortestDoubles(Array(canonical.utf8), mode: .canonical).rewrite(.document(["d": 0.5])) == Array(canonical.utf8)
    )
}

@Test("invalid JSON reports a readable failure")
func invalid() {
    let error = #expect(throws: ExtendedJSON.Failure.self) { _ = try ExtendedJSON.document(from: "{ a: ") }
    #expect(error?.description.isEmpty == false)
    #expect(
        throws: ExtendedJSON.Failure.self,
        performing: { _ = try ExtendedJSON.document(from: #"{"x": {"$numberLong": "nope"}}"#) })
}

@Test("NDJSON files stream document by document, reporting the failing line")
func ndjson() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("ejson-\(UUID().uuidString).ndjson")
    defer { try? FileManager.default.removeItem(at: url) }
    let lines = [
        #"{"a": 1}"#, #"{"b": {"$numberLong": "5"}}"#, #"{"c": "ok"}"#, #"{"d": oops}"#,
    ]
    try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)

    let reader = try ExtendedJSONFileReader(url: url)
    #expect(try reader.next()?["a"] == .int32(1))
    #expect(try reader.next()?["b"] == .int64(5))
    #expect(try reader.next()?["c"] == .string("ok"))
    let error = #expect(throws: ExtendedJSON.Failure.self) { _ = try reader.next() }
    #expect(error?.message.hasPrefix("Document 4:") == true)
    #expect(reader.count == 3)

    try #"{"only": true}"#.write(to: url, atomically: true, encoding: .utf8)
    let single = try ExtendedJSONFileReader(url: url)
    #expect(try single.next() != nil)
    #expect(try single.next() == nil)
    #expect(throws: ExtendedJSON.Failure.self) {
        _ = try ExtendedJSONFileReader(url: url.appendingPathExtension("missing"))
    }
}

@Test("a second object after the first is refused rather than silently dropped")
func trailingObjectsRefused() throws {
    #expect(throws: ExtendedJSON.Failure.self) { _ = try ExtendedJSON.document(from: #"{"a":1} {"b":2}"#) }
    #expect(throws: ExtendedJSON.Failure.self) { _ = try ExtendedJSON.document(from: #"{"a":1} xyz"#) }
    #expect(try ExtendedJSON.document(from: "  {\"a\": 1}\n\n ")["a"] == .int32(1))
    #expect(throws: ExtendedJSON.Failure.self) { _ = try ExtendedJSON.array(from: #"[1]} {"x": 2"#) }
}

// QA F-M7-8: the raw editor showed the whole document on one line.
@Test(
    "indented EJSON puts a field per line and short values on one line, and parses back byte for byte",
    .spec("EDT-02"))
func indentedLayout() throws {
    let document = try BSONDocument([
        ("_id", .objectId(ObjectId(hex: "64f1a2b3c4d5e6f708192a3b")!)),
        ("name", .string("Zürich — \"{[q]}\", \\ 🦬")), ("empty", .document([:])), ("none", .array(BSONDocument())),
        ("tags", .array(BSONDocument(array: [.string("a"), .double(0.1)]))),
        ("address", .document(["city": "Paris", "geo": .array(BSONDocument(array: [2.35, 48.85]))])),
        ("long", .array(BSONDocument(array: (0..<40).map { .int32(Int32($0)) }))),
        ("deep", .document(["a": .document(["b": .document(["c": .string(String(repeating: "x", count: 90))])])])),
    ])
    let text = ExtendedJSON.indentedString(document)
    let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
    #expect(lines.first == "{" && lines.last == "}")
    #expect(lines[1] == #"  "_id": { "$oid": "64f1a2b3c4d5e6f708192a3b" },"#)
    #expect(lines.contains(#"  "empty": {},"#) && lines.contains(#"  "none": [],"#))
    #expect(lines.contains(#"  "tags": ["a", 0.1],"#))
    #expect(lines.contains(#"  "address": { "city": "Paris", "geo": [2.35, 48.85] },"#))
    #expect(lines.contains(#"  "long": ["#) && lines.contains("    0,") && lines.contains("    39"))
    #expect(lines.contains(#"      "b": {"#))  // too long for one line: opened level by level
    #expect(lines.allSatisfy { $0.utf8.count <= 80 || $0.contains("xxxx") })
    #expect(try ExtendedJSON.document(from: text).bytes == document.bytes)
    let canonical = ExtendedJSON.indentedString(document, mode: .canonical)
    #expect(canonical.contains(#"  "_id": { "$oid": "64f1a2b3c4d5e6f708192a3b" },"#))
    #expect(try ExtendedJSON.document(from: canonical).bytes == document.bytes)
    #expect(ExtendedJSON.indentedString([:]) == "{}")
}

@Test("indenting keeps every BSON type exact, in both modes", .spec("EDT-02"))
func indentedTypes() throws {
    let id = try #require(ObjectId(hex: "650000000000000000000002"))
    let document = try BSONDocument([
        ("double", .double(-0.0)), ("tiny", .double(5e-324)), ("string", .string("é\u{0}x\n\t\"")),
        ("binary", .binary(BSONBinary(subtype: 4, data: Array(repeating: 7, count: 16)))), ("undefined", .undefined),
        ("objectId", .objectId(id)), ("bool", .bool(false)), ("date", .date(-1)), ("null", .null),
        ("regex", .regex(BSONRegex(pattern: "a+\"}", options: "im"))),
        ("dbPointer", .dbPointer(namespace: "db.c", id: id)),
        ("code", .code("f({})")), ("symbol", .symbol("s")), ("scope", .codeWithScope(code: "x", scope: ["y": 0.1])),
        ("int", .int32(-7)), ("timestamp", .timestamp(BSONTimestamp(t: 1, i: 2))), ("long", .int64(.min)),
        ("decimal", .decimal128(try #require(Decimal128("12345678901234567890.1234567890")))), ("minKey", .minKey),
        ("maxKey", .maxKey), ("", .string("empty name")), ("a.b", 1), ("$x", 2),
    ])
    for mode in ExtendedJSON.Mode.allCases {
        let text = ExtendedJSON.indentedString(document, mode: mode)
        let lines = text.split(separator: "\n")
        for key in document.keys {
            #expect(lines.contains { $0.hasPrefix("  \"\(key)\": ") }, "\(key)")
        }
        #expect(try ExtendedJSON.document(from: text).bytes == document.bytes, "\(mode)")
    }
}

@Test("text that isn't one well-formed object or array is left as it is")
func layoutOfMalformedText() {
    let malformed = [
        #"{ "a" : "#, #"{ "a" : 1 ]"#, #"[ 1, ]"#, #"{ "a" 1 }"#, #"{ "a" : 1, }"#, #""x""#, "{ } { }",
        #"{ "a" : "unterminated }"#, "}", "", #"{ "a" : 1 "b" : 2 }"#, #"{ 1 : 2 }"#, "[ 1 2 ]", "{ , }", "[ : ]",
        // Nested containers laid out on one line too (QA review D9: `[ 1 2 ]` inside became `[12]`).
        #"{ "a" : [ 1 2 ] }"#, #"{ "a" : [ true false ] }"#, #"{ "a" : { "b" 1 } }"#, "[ [ 1 2 ] ]",
        #"{ "a" : [ 1 : 2 ] }"#, #"{ "a" : [ 1, ] }"#, #"{ "a" : { "b" : } }"#,
    ]
    for text in malformed {
        #expect(JSONLayout.indented(Array(text.utf8)) == Array(text.utf8), "\(text)")
    }
    #expect(
        String(decoding: JSONLayout.indented(Array("[ 1, [ ], { } ]".utf8)), as: UTF8.self) == "[\n  1,\n  [],\n  {}\n]"
    )
}

@Test("syntax errors say where the text stops being JSON", .spec("EDT-02"))
func syntaxPositions() {
    func syntax(_ text: String) -> ExtendedJSON.Failure.Syntax? {
        do {
            _ = try ExtendedJSON.document(from: text)
            return nil
        } catch {
            return error.syntax
        }
    }
    #expect(syntax("{\"a\": 1,\n \"b\": x}") == .unexpected(offset: 15, reason: "SPECIAL_EXPECTED"))
    #expect(syntax("{\"a\": 1,}") == .unexpected(offset: 8, reason: "TRAILING_COMMA"))
    #expect(syntax("{\"a\": 1\n \"b\": 2}") == .unexpected(offset: 9, reason: "STRAY_TOKEN"))
    #expect(syntax("{\"a\": 1,\n \"b\": 2") == .incomplete)
    #expect(syntax(#"{"a": 1} x"#) != nil)  // after the object, from the second read
    // Offsets count from the start of the text, past libbson's read buffer.
    guard
        case .unexpected(let offset, _)? = syntax(
            "{\"a\": \"" + String(repeating: "x", count: 40_000) + "\", \"b\": ?}")
    else {
        Issue.record("no position")
        return
    }
    #expect(offset == 40_015)
    // Well-formed JSON that isn't valid Extended JSON, or isn't an object, has no position.
    #expect(syntax(#"{"a": {"$oid": "zz"}}"#) == nil)
    let array = #expect(throws: ExtendedJSON.Failure.self) { _ = try ExtendedJSON.document(from: " [1]") }
    #expect(array?.message == "Expected a JSON object, between { and }." && array?.syntax == nil)
    #expect(
        ExtendedJSON.Failure.syntax(in: #"Got parse error at """, position 9: "STRAY_TOKEN""#)
            == .unexpected(offset: 9, reason: "STRAY_TOKEN"))
    #expect(ExtendedJSON.Failure.syntax(in: #"Got parse error at "x", position -1: "X""#) == nil)
    #expect(ExtendedJSON.Failure.syntax(in: #"Got parse error at "x", position 3"#) == nil)
    #expect(ExtendedJSON.Failure.syntax(in: "Number \"1x\" is invalid") == nil)
}

@Test("Tallhorn's own refusals keep an English message for agents beside the localized one")
func englishRefusals() {
    // QA review D10: an agent passing "[1]" read the refusal in the Mac's language.
    for (text, english) in [
        ("[1]", "Expected a JSON object, between { and }."),
        (#"{"a": 1} {"b": 2}"#, "Expected one JSON object; there's more after it."),
    ] {
        do {
            _ = try ExtendedJSON.document(from: text)
            Issue.record("\(text) should be refused")
        } catch {
            #expect(error.englishMessage == english)
        }
    }
    do {
        _ = try ExtendedJSON.document(from: "{")
    } catch {
        #expect(error.englishMessage == error.message)  // the parser's own words are English already
    }
}
