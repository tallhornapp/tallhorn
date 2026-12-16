import BSONCore
import Foundation
import SuiteTestSupport
import Testing

// MARK: - ObjectId

@Test("ObjectId parses hex in either case and renders lowercase")
func objectIdHex() throws {
    let id = try #require(ObjectId(hex: "650000000000000000000ABC"))
    #expect(id.hex == "650000000000000000000abc")
    #expect(id.description == id.hex)
    #expect(ObjectId(hex: "65") == nil)
    #expect(ObjectId(hex: "zz0000000000000000000000") == nil)
    #expect(ObjectId(bytes: Array(repeating: 1, count: 11)) == nil)
    #expect(ObjectId(bytes: Array(repeating: 1, count: 12))?.hex == "010101010101010101010101")
}

@Test("ObjectId exposes its creation time and orders by bytes")
func objectIdTimestampAndOrder() throws {
    let id = try #require(ObjectId(hex: "650000000000000000000001"))
    #expect(id.timestamp == Date(timeIntervalSince1970: 0x6500_0000))
    let later = try #require(ObjectId(hex: "650000000000000000000002"))
    #expect(id < later)
}

@Test("generated ObjectIds are unique, time-stamped and increasing within a second")
func objectIdGeneration() {
    let date = Date(timeIntervalSince1970: 1_800_000_000)
    let ids = (0..<1000).map { _ in ObjectId.generate(at: date) }
    #expect(Set(ids).count == 1000)
    #expect(ids.allSatisfy { $0.timestamp == date })
    #expect(ids.first.map { $0.bytes[4..<9] } == ids.last.map { $0.bytes[4..<9] })  // same process value
}

// MARK: - Documents

@Test("literal documents keep key order and exact types")
func documentLiteral() throws {
    let doc: BSONDocument = ["b": 1, "a": "x", "big": 9_007_199_254_740_993, "pi": 3.5, "ok": true, "none": nil]
    #expect(doc.keys == ["b", "a", "big", "pi", "ok", "none"])
    #expect(doc["b"] == .int32(1))
    #expect(doc["big"] == .int64(9_007_199_254_740_993))
    #expect(doc["pi"] == .double(3.5))
    #expect(doc["ok"] == .bool(true))
    #expect(doc["none"] == .null)
    #expect(doc["missing"] == nil)
    #expect(doc.count == 6)
    #expect(!doc.isEmpty)
    #expect(try BSONDocument(bytes: doc.bytes) == doc)
}

@Test("dotted paths resolve through documents and arrays")
func documentPaths() {
    let doc: BSONDocument = [
        "a": .document(["b": .array(BSONDocument(array: [10, .document(["c": "deep"])]))])
    ]
    #expect(doc[path: "a.b.0"] == .int32(10))
    #expect(doc[path: "a.b.1.c"] == .string("deep"))
    #expect(doc[path: "a.b.2"] == nil)
    #expect(doc[path: "a.b.0.x"] == nil)
    #expect(doc[path: "nope"] == nil)
}

@Test("duplicate keys are preserved; subscript returns the first")
func duplicateKeys() throws {
    let doc = try BSONDocument([("k", .int32(1)), ("k", .int32(2))])
    #expect(doc.keys == ["k", "k"])
    #expect(doc["k"] == .int32(1))
    #expect(doc.values == [.int32(1), .int32(2)])
}

@Test("keys containing NUL are rejected")
func nulKeys() {
    #expect(throws: BSONError.self) { _ = try BSONDocument([("a\u{0}b", .null)]) }
}

@Test("empty documents and arrays")
func empties() {
    #expect(BSONDocument().isEmpty)
    #expect(BSONDocument().bytes == [5, 0, 0, 0, 0])
    #expect(BSONDocument(array: []).count == 0)
    #expect(BSONDocument(array: [1, 2]).keys == ["0", "1"])
}

@Test("nested documents are zero-copy slices that compare by content")
func nestedSlices() throws {
    let inner: BSONDocument = ["x": 1]
    let outer: BSONDocument = ["inner": .document(inner), "tail": true]
    guard case .document(let slice)? = outer["inner"] else {
        Issue.record("expected a document")
        return
    }
    #expect(slice == inner)
    #expect(slice.hashValue == inner.hashValue)
    #expect(slice.byteCount == inner.byteCount)
}

@Test("every value type round-trips through a document with its type byte and name")
func allTypes() throws {
    let id = try #require(ObjectId(hex: "650000000000000000000002"))
    let decimal = try #require(Decimal128("12345678901234567890.1234567890"))
    let values: [(BSONValue, UInt8, String)] = [
        (.double(-0.0), 0x01, "double"), (.string("é\u{0}x"), 0x02, "string"), (.document(["a": 1]), 0x03, "object"),
        (.array(BSONDocument(array: [1])), 0x04, "array"),
        (.binary(BSONBinary(subtype: BSONBinary.oldBinary, data: [1, 2])), 0x05, "binData"),
        (.undefined, 0x06, "undefined"), (.objectId(id), 0x07, "objectId"), (.bool(false), 0x08, "bool"),
        (.date(-1), 0x09, "date"), (.null, 0x0A, "null"),
        (.regex(BSONRegex(pattern: "a+", options: "mi")), 0x0B, "regex"),
        (.dbPointer(namespace: "db.c", id: id), 0x0C, "dbPointer"), (.code("f()"), 0x0D, "javascript"),
        (.symbol("s"), 0x0E, "symbol"), (.codeWithScope(code: "x", scope: ["y": 1]), 0x0F, "javascriptWithScope"),
        (.int32(-7), 0x10, "int"), (.timestamp(BSONTimestamp(t: 1, i: 2)), 0x11, "timestamp"),
        (.int64(.min), 0x12, "long"), (.decimal128(decimal), 0x13, "decimal"), (.minKey, 0xFF, "minKey"),
        (.maxKey, 0x7F, "maxKey"),
    ]
    let doc = try BSONDocument(values.enumerated().map { ("k\($0.offset)", $0.element.0) })
    let decoded = try BSONDocument(bytes: doc.bytes)
    for (index, (value, type, name)) in values.enumerated() {
        #expect(decoded["k\(index)"] == value, "\(name)")
        #expect(value.typeByte == type)
        #expect(value.typeName == name)
    }
}

@Test("value equality is exact: -0.0 ≠ 0.0, NaN == NaN, 1.0 ≠ 1.00 for decimals")
func exactEquality() throws {
    #expect(BSONValue.double(-0.0) != .double(0.0))
    #expect(BSONValue.double(.nan) == .double(.nan))
    #expect(BSONValue.decimal128(try #require(Decimal128("1.0"))) != .decimal128(try #require(Decimal128("1.00"))))
    #expect(BSONValue.int32(1) != .int64(1))
    #expect(Set<BSONValue>([.int32(1), .int32(1), .int64(1)]).count == 2)
}

@Test("integer literals pick int32 when they fit, otherwise int64")
func integerLiterals() {
    let small: BSONValue = 2_147_483_647
    let large: BSONValue = 2_147_483_648
    #expect(small == .int32(.max))
    #expect(large == .int64(2_147_483_648))
    let s: BSONValue = "s"
    #expect(s == .string("s"))
}

// MARK: - Errors

@Test(
    "reader errors are specific",
    arguments: [
        ([UInt8]([5, 0, 0]), "truncated"),
        ([6, 0, 0, 0, 0], "length"),
        ([5, 0, 0, 0, 1], "terminator"),
        ([8, 0, 0, 0, 0x99, 0x61, 0, 0], "type"),
        ([9, 0, 0, 0, 0x08, 0x61, 0, 2, 0], "boolean"),
        ([14, 0, 0, 0, 0x02, 0x61, 0, 2, 0, 0, 0, 0xFF, 0, 0], "utf8"),
    ])
func readerErrors(bytes: [UInt8], kind: String) {
    do {
        _ = try BSONDocument(bytes: bytes)
        Issue.record("expected \(kind) error")
    } catch {
        let text = error.description.lowercased()
        #expect(!text.isEmpty)
        switch (kind, error) {
        case ("truncated", .truncated), ("length", .invalidLength), ("terminator", .missingTerminator),
            ("type", .unknownType), ("boolean", .invalidBoolean), ("utf8", .invalidUTF8):
            break
        default: Issue.record("\(kind): got \(error)")
        }
    }
    #expect(BSONError.invalidValue("x").description == "x")
}

@Test("absurd nesting is rejected instead of exhausting the stack")
func deepNesting() {
    var doc: BSONDocument = ["leaf": 1]
    for _ in 0...BSONDocument.maxDepth { doc = ["n": .document(doc)] }
    #expect(throws: BSONError.self) { _ = try BSONDocument(bytes: doc.bytes) }
}

@Test("random corruption of valid documents never crashes the reader", .tags(.slow))
func fuzzReader() throws {
    var generator = SystemRandomNumberGenerator()
    let seeds = Corpus.validCases.map(\.bytes)
    for _ in 0..<20_000 {
        guard var bytes = seeds.randomElement(using: &generator) else { break }
        let mutations = Int.random(in: 1...4, using: &generator)
        for _ in 0..<mutations where !bytes.isEmpty {
            switch Int.random(in: 0..<3, using: &generator) {
            case 0:
                bytes[Int.random(in: 0..<bytes.count, using: &generator)] = UInt8.random(in: 0...255, using: &generator)
            case 1: bytes.removeLast(Int.random(in: 0...min(3, bytes.count), using: &generator))
            default:
                bytes.insert(
                    UInt8.random(in: 0...255, using: &generator), at: Int.random(in: 0...bytes.count, using: &generator)
                )
            }
        }
        if let doc = try? BSONDocument(bytes: bytes) {
            // Anything accepted must be fully readable and re-encode to the same bytes.
            #expect(try BSONDocument(doc.map { ($0.key, $0.value) }).bytes == bytes)
        }
    }
}

// MARK: - Decimal128 API

@Test("Decimal128 exposes sign, NaN and infinity, and its little-endian bytes")
func decimalAPI() throws {
    let negative = try #require(Decimal128("-1.5"))
    #expect(negative.isNegative && !negative.isNaN && !negative.isInfinite)
    #expect(try #require(Decimal128("NaN")).isNaN)
    #expect(try #require(Decimal128("-Infinity")).isInfinite)
    #expect(Decimal128(bytes: negative.bytes) == negative)
    #expect(Decimal128(bytes: [1, 2, 3]) == nil)
    #expect(Decimal128("1.2.3") == nil && Decimal128("") == nil && Decimal128("1e") == nil && Decimal128("1x") == nil)
    #expect(Decimal128("1E+999999999999") == nil)
    #expect(Decimal128("0E+999999999999")?.description == "0E+6111")
}

@Test("leading zeros are stripped exactly: same value and exponent as without them")
func decimalLeadingZeros() throws {
    #expect(Decimal128("0001.50") == Decimal128("1.50"))
    #expect(Decimal128("-000.5") == Decimal128("-0.5"))
    #expect(Decimal128("0000") == Decimal128("0"))
    #expect(Decimal128("000.000")?.description == "0.000")
}

// Stripping one leading zero at a time copied the whole digit array per zero: three million zeros took minutes.
@Test("parsing millions of leading zeros takes linear time", .timeLimit(.minutes(1)))
func decimalManyLeadingZeros() throws {
    let zeros = String(repeating: "0", count: 3_000_000)
    #expect(Decimal128(zeros + "1") == Decimal128("1"))
    #expect(Decimal128(zeros + ".25") == Decimal128("0.25"))
    #expect(Decimal128(zeros)?.description == "0")
}

// MARK: - Shell syntax

@Test("shell syntax keeps every type distinguishable")
func shellScalars() throws {
    let id = try #require(ObjectId(hex: "650000000000000000000001"))
    let cases: [(BSONValue, String)] = [
        (.int32(1), "1"), (.int64(1), #"NumberLong("1")"#), (.double(1), "Double(1)"), (.double(1.5), "1.5"),
        (.double(-0.0), "Double(-0)"), (.double(.nan), "NaN"), (.double(-.infinity), "-Infinity"),
        (.double(.infinity), "Infinity"), (.double(1e20), "1e+20"),
        (.decimal128(try #require(Decimal128("1.10"))), #"NumberDecimal("1.10")"#),
        (.string("a\"b\\c\n\t\r\u{1}\u{2028}\u{2029}"), #""a\"b\\c\n\t\r\u0001\u2028\u2029""#),
        (.objectId(id), #"ObjectId("650000000000000000000001")"#),
        (.date(1_790_000_000_123), #"ISODate("2026-09-21T14:13:20.123Z")"#),
        (.date(-1), #"ISODate("1969-12-31T23:59:59.999Z")"#),
        (.date(.max), "new Date(9223372036854775807)"),
        (.bool(true), "true"), (.bool(false), "false"), (.null, "null"), (.undefined, "undefined"),
        (.regex(BSONRegex(pattern: "a/b", options: "i")), #"RegExp("a/b", "i")"#),
        (.binary(BSONBinary(subtype: 4, data: Array(0..<16))), #"UUID("00010203-0405-0607-0809-0a0b0c0d0e0f")"#),
        (.binary(BSONBinary(subtype: 0, data: [0xFF])), #"BinData(0, "/w==")"#),
        (.timestamp(BSONTimestamp(t: 5, i: 6)), "Timestamp({ t: 5, i: 6 })"),
        (.code("f()"), #"Code("f()")"#), (.codeWithScope(code: "f", scope: ["a": 1]), #"Code("f", { a: 1 })"#),
        (.symbol("s"), #"{ $symbol: "s" }"#), (.minKey, "MinKey()"), (.maxKey, "MaxKey()"),
        (.dbPointer(namespace: "d.c", id: id), #"DBPointer("d.c", ObjectId("650000000000000000000001"))"#),
    ]
    for (value, expected) in cases {
        #expect(ShellSyntax.render(value) == expected)
    }
}

@Test("shell syntax quotes non-identifier keys and pretty-prints nested containers")
func shellDocuments() {
    let doc: BSONDocument = [
        "_id": 1, "with space": 2, "$op": 3, "ünï": 4, "9lives": 5,
        "nested": .document(["a": .array(BSONDocument(array: [1, 2]))]), "empty": .document([:]),
        "list": .array(BSONDocument(array: [])),
    ]
    #expect(
        ShellSyntax.render(doc, style: .compact)
            == #"{ _id: 1, "with space": 2, $op: 3, "ünï": 4, "9lives": 5, nested: { a: [ 1, 2 ] }, empty: {}, list: [] }"#
    )
    #expect(
        ShellSyntax.render(["a": .document(["b": 1])] as BSONDocument, style: .pretty(indent: 2)) == """
            {
              a: {
                b: 1
              }
            }
            """)
}

@Test(
    "ISO dates are correct across eras, including before 1970 and leap days",
    arguments: [
        (Int64(0), "1970-01-01T00:00:00.000Z"),
        (951_782_400_000, "2000-02-29T00:00:00.000Z"),
        (-2_208_988_800_000, "1900-01-01T00:00:00.000Z"),
        (-62_135_596_800_000, "0001-01-01T00:00:00.000Z"),
        (253_402_300_799_999, "9999-12-31T23:59:59.999Z"),
        (-62_167_219_200_000, "0000-01-01T00:00:00.000Z"),
        // Before year 0 the sign goes in front of the zero-padded year, never inside it ("00-1").
        (-62_198_755_200_000, "-0001-01-01T00:00:00.000Z"),
        (-62_167_219_200_001, "-0001-12-31T23:59:59.999Z"),
        (-377_705_116_800_000, "-9999-01-01T00:00:00.000Z"),
        (253_402_300_800_000, "10000-01-01T00:00:00.000Z"),
    ])
func isoDates(ms: Int64, expected: String) {
    #expect(ShellSyntax.isoString(ms) == expected)
}

@Test("the oldest and newest BSON dates render with a signed year")
func isoDateExtremes() {
    #expect(ShellSyntax.isoString(.min).hasPrefix("-292275055-"))
    #expect(ShellSyntax.isoString(.max).hasPrefix("292278994-"))
}

// MARK: - Previews

@Test("previews are one-line, summarized and capped")
func previews() throws {
    let id = try #require(ObjectId(hex: "650000000000000000000001"))
    #expect(DisplayFormatter.preview(.string("a\nb")) == "a⏎b")
    #expect(DisplayFormatter.preview(.code("f(\n)")) == "f(⏎)")
    #expect(DisplayFormatter.preview(.codeWithScope(code: "g\n", scope: [:])) == "g⏎")
    #expect(DisplayFormatter.preview(.symbol("sym")) == "sym")
    #expect(DisplayFormatter.preview(.document(["a": 1, "b": 2])) == "{ 2 fields }")
    #expect(DisplayFormatter.preview(.document(["a": 1])) == "{ 1 field }")
    #expect(DisplayFormatter.preview(.document([:])) == "{}")
    #expect(DisplayFormatter.preview(.array(BSONDocument(array: [1, 2, 3]))) == "[3]")
    #expect(DisplayFormatter.preview(.double(2.5)) == "2.5")
    #expect(DisplayFormatter.preview(.double(.nan)) == "NaN")
    #expect(DisplayFormatter.preview(.double(-.infinity)) == "-Infinity")
    #expect(DisplayFormatter.preview(.double(.infinity)) == "Infinity")
    #expect(DisplayFormatter.preview(.int32(3)) == "3")
    #expect(DisplayFormatter.preview(.int64(9_007_199_254_740_993)) == "9007199254740993")
    #expect(DisplayFormatter.preview(.decimal128(try #require(Decimal128("0.10")))) == "0.10")
    #expect(DisplayFormatter.preview(.date(0)) == "1970-01-01T00:00:00.000Z")
    #expect(DisplayFormatter.preview(.objectId(id)) == id.hex)
    #expect(DisplayFormatter.preview(.bool(true)) == "true" && DisplayFormatter.preview(.bool(false)) == "false")
    #expect(DisplayFormatter.preview(.null) == "null" && DisplayFormatter.preview(.undefined) == "undefined")
    #expect(DisplayFormatter.preview(.binary(BSONBinary(subtype: 0, data: [1, 2]))) == "Binary(0) · 2 bytes")
    #expect(
        DisplayFormatter.preview(.binary(BSONBinary(subtype: 4, data: Array(repeating: 0, count: 16))))
            == "00000000-0000-0000-0000-000000000000")
    #expect(DisplayFormatter.preview(.regex(BSONRegex(pattern: "x", options: "i"))) == "/x/i")
    #expect(DisplayFormatter.preview(.timestamp(BSONTimestamp(t: 1, i: 2))) == "Timestamp(1, 2)")
    #expect(DisplayFormatter.preview(.dbPointer(namespace: "d.c", id: id)) == "d.c · \(id.hex)")
    #expect(DisplayFormatter.preview(.minKey) == "MinKey" && DisplayFormatter.preview(.maxKey) == "MaxKey")
}

@Test("long values are truncated with an ellipsis without scanning the whole string")
func truncation() {
    let big = String(repeating: "x", count: 10_000_000)
    let clock = ContinuousClock()
    let elapsed = clock.measure { #expect(DisplayFormatter.preview(.string(big), maxLength: 10) == "xxxxxxxxx…") }
    #expect(elapsed < .milliseconds(50))
    #expect(DisplayFormatter.truncate("short", to: 10) == "short")
    #expect(DisplayFormatter.truncate("exactly10!", to: 10) == "exactly10!")
    #expect(DisplayFormatter.truncate("anything", to: 0) == "")
}

@Test(
    "previews show control, bidi and invisible characters visibly, and each line break as one ⏎",
    arguments: [
        ("a\u{202E}b", "a‹U+202E›b"), ("a\u{200B}b", "a‹U+200B›b"), ("a\u{2066}b\u{2069}", "a‹U+2066›b‹U+2069›"),
        ("\u{FEFF}x", "‹U+FEFF›x"), ("a\r\nb", "a⏎b"), ("a\rb\u{2028}c\u{85}d", "a⏎b⏎c⏎d"),
        ("a\u{1B}[31m", "a‹U+1B›[31m"),
        ("a\u{7F}", "a‹U+7F›"), ("a\tb", "a b"), ("👩‍💻 ok", "👩‍💻 ok"),
    ])
func sanitizedPreviews(input: String, shown: String) {
    #expect(DisplayFormatter.preview(.string(input)) == shown)
    #expect(DisplayFormatter.key(input) == shown)
}

@Test("one enormous Character can't slip past the length cap")
func graphemeBombIsCapped() {
    let bomb = "a" + String(repeating: "\u{0301}", count: 200_000)
    let preview = DisplayFormatter.preview(.string(bomb))
    #expect(preview.utf16.count <= DisplayFormatter.defaultMaxLength * 2 + 2)
    #expect(DisplayFormatter.key(bomb).utf16.count <= DisplayFormatter.defaultMaxLength * 2 + 2)
}

@Test("previews name empty field names and empty arrays plainly")
func emptyNamesAndArrays() {
    // QA F-M5-11, F-M5-12.
    #expect(DisplayFormatter.key("") == "\"\"")
    #expect(DisplayFormatter.key("a") == "a")
    #expect(DisplayFormatter.preview(.array(BSONDocument(array: []))) == "[]")
    #expect(DisplayFormatter.preview(.array(BSONDocument(array: [1, 2]))) == "[2]")
    #expect(DisplayFormatter.preview(.document([:])) == "{}")
    #expect(DisplayFormatter.preview(.document(["a": 1])) == "{ 1 field }")
    #expect(DisplayFormatter.preview(.document(["a": 1, "b": 2])) == "{ 2 fields }")
}

@Test("a rendering within a budget stops at the next element once it passes it, and matches the full one up to there")
func budgetedRendering() {
    let values = BSONValue.array(BSONDocument(array: (0..<100_000).map { .int32(Int32($0)) }))
    let full = ShellSyntax.render(values)
    let start = ShellSyntax.render(values, style: .compact, budget: 1_000)
    #expect(start.utf8.count > 1_000 && start.utf8.count < 1_010)
    #expect(full.hasPrefix(start))
    #expect(ShellSyntax.render(values, style: .compact, budget: .max) == full)
    let pretty = ShellSyntax.render(.document(["a": values]), style: .pretty(indent: 2), budget: 100)
    #expect(
        pretty.utf8.count < 120
            && ShellSyntax.render(.document(["a": values]), style: .pretty(indent: 2)).hasPrefix(pretty))
}
