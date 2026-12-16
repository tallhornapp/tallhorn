import BSONCore
import BisonDomain
import Foundation
import SuiteTestSupport
import Testing

private let oid = ObjectId(hex: "650000000000000000000001")!
private let uuidBytes: [UInt8] = [
    0x12, 0x3e, 0x45, 0x67, 0xe8, 0x9b, 0x12, 0xd3, 0xa4, 0x56, 0x42, 0x66, 0x14, 0x17, 0x40, 0x00,
]
private let berlin = TimeZone(identifier: "Europe/Berlin")!
private let kolkata = TimeZone(identifier: "Asia/Kolkata")!
private let newYork = TimeZone(identifier: "America/New_York")!

private func decimal(_ text: String) -> BSONValue { .decimal128(Decimal128(text)!) }

private func parse(_ text: String, _ type: BSONEditType, _ zone: TimeZone = .gmt) -> Result<BSONValue, EditError> {
    EditableValue.parse(text, as: type, timeZone: zone)
}

@Test("every BSON value maps to its editor type", .spec("EDT-01"))
func editTypes() {
    let cases: [(BSONValue, BSONEditType)] = [
        ("s", .string), (1, .int32), (.int64(1), .int64), (1.5, .double), (decimal("1"), .decimal128),
        (true, .bool), (.date(0), .date), (.objectId(oid), .objectId), (.null, .null), (obj(["a": 1]), .object),
        (arr(1), .array), (.binary(BSONBinary(subtype: 0, data: [1])), .binary),
        (.binary(BSONBinary(subtype: 4, data: uuidBytes)), .uuid),
        (.binary(BSONBinary(subtype: 4, data: [1])), .binary),
        (.binary(BSONBinary(subtype: 3, data: uuidBytes)), .binary),
        (.timestamp(BSONTimestamp(t: 1, i: 2)), .timestamp),
        (.regex(BSONRegex(pattern: "a", options: "")), .regex), (.minKey, .minKey), (.maxKey, .maxKey),
        (.undefined, .other), (.code("x"), .javascript), (.symbol("x"), .other),
        (.codeWithScope(code: "x", scope: [:]), .other), (.dbPointer(namespace: "a.b", id: oid), .other),
    ]
    for (value, type) in cases { #expect(BSONEditType(of: value) == type, "\(value)") }
    #expect(BSONEditType.menuTypes.count == 17)
    #expect(!BSONEditType.menuTypes.contains(.other) && !BSONEditType.menuTypes.contains(.javascript))
    #expect(Set(BSONEditType.allCases.map(\.displayName)).count == BSONEditType.allCases.count)
    #expect(BSONEditType.allCases.filter(\.isTextEditable).count == 13)
    #expect(BSONEditType.allCases.filter(\.isContainer) == [.object, .array])
}

private let roundTripValues: [BSONValue] = [
    "", "héllo\nworld", "😀 \"quoted\"", "  padded  ",
    .int32(0), .int32(.max), .int32(.min), .int32(-42),
    .int64(9_007_199_254_740_993), .int64(.max), .int64(.min), .int64(0),
    .double(0.1), .double(-0.0), .double(0), .double(1), .double(1e16), .double(5e-324),
    .double(.greatestFiniteMagnitude), .double(-123.456), .double(.nan), .double(.infinity), .double(-.infinity),
    decimal("1.10"), decimal("-0"), decimal("1E+3"), decimal("0.000001"), decimal("1E-7"),
    decimal("1.234567890123456789012345678901234E+6000"), decimal("NaN"), decimal("-Infinity"),
    true, false,
    .date(0), .date(1_727_526_300_123), .date(-1), .date(-62_167_219_200_000), .date(253_402_300_799_999),
    .date(253_402_300_800_000), .date(.max), .date(.min), .date(1_709_208_000_000),
    .objectId(oid),
    .binary(BSONBinary(subtype: 0, data: [])), .binary(BSONBinary(subtype: 0, data: [0, 255, 7])),
    .binary(BSONBinary(subtype: 4, data: uuidBytes)),
    .timestamp(BSONTimestamp(t: 0, i: 0)), .timestamp(BSONTimestamp(t: .max, i: .max)),
    .regex(BSONRegex(pattern: "^a/b$", options: "im")), .regex(BSONRegex(pattern: "", options: "")),
    .null, .minKey, .maxKey, .code("function () { return \"}\" }"), .code(""),
    obj(["a": 1, "b": obj(["c": .int64(2)])]), arr(1, "two", arr(3)), obj([:]), arr(),
]

@Test(
    "editText parses back to the identical value in any time zone", .spec("EDT-01", "EDT-04", "EDT-08"),
    arguments: [TimeZone.gmt, berlin, kolkata, newYork])
func editTextRoundTrip(zone: TimeZone) throws {
    for value in roundTripValues {
        let type = BSONEditType(of: value)
        let text = EditableValue.editText(for: value, timeZone: zone)
        let subtype: UInt8 = if case .binary(let b) = value { b.subtype } else { 0 }
        let parsed = EditableValue.parse(text, as: type, timeZone: zone, binarySubtype: subtype)
        #expect(parsed == .success(value), "\(text) as \(type)")
    }
}

@Test("edit text is exact: full Int64 digits, Decimal128 exponent, shortest doubles, ms dates", .spec("EDT-08"))
func editTextFormats() {
    let expectations: [(BSONValue, String)] = [
        (.int64(9_007_199_254_740_993), "9007199254740993"), (decimal("1.10"), "1.10"), (decimal("1E+3"), "1E+3"),
        (.double(-0.0), "-0.0"), (.double(.nan), "NaN"), (.double(-.infinity), "-Infinity"), (.double(1), "1.0"),
        (.double(0.1), "0.1"), (.double(1e16), "1e+16"), (.date(1_727_526_300_123), "2024-09-28T12:25:00.123Z"),
        (.date(253_402_300_800_000), "253402300800000"), (.objectId(oid), "650000000000000000000001"),
        (.binary(BSONBinary(subtype: 4, data: uuidBytes)), "123e4567-e89b-12d3-a456-426614174000"),
        (.binary(BSONBinary(subtype: 0, data: [0, 255, 7])), "AP8H"),
        (.timestamp(BSONTimestamp(t: 1_700_000_000, i: 1)), "1700000000,1"),
        (.regex(BSONRegex(pattern: "a/b", options: "i")), "/a/b/i"), (true, "true"), (.null, "null"),
        (.minKey, "MinKey"), (.maxKey, "MaxKey"), (obj(["a": 1]), "{ a: 1 }"), (.code("f()"), "f()"),
    ]
    for (value, text) in expectations { #expect(EditableValue.editText(for: value) == text) }

    let ms: Int64 = 1_727_526_300_123
    #expect(EditableValue.dateText(ms, timeZone: berlin) == "2024-09-28T14:25:00.123+02:00")
    #expect(EditableValue.dateText(ms, timeZone: kolkata) == "2024-09-28T17:55:00.123+05:30")
    #expect(EditableValue.dateText(ms, timeZone: newYork) == "2024-09-28T08:25:00.123-04:00")
    // Historical offsets with seconds (Paris local mean time before 1911).
    let paris = TimeZone(identifier: "Europe/Paris")!
    let text = EditableValue.dateText(-2_208_988_800_000, timeZone: paris)
    #expect(text == "1900-01-01T00:09:21.000+00:09:21")
    #expect(parse(text, .date, paris) == .success(.date(-2_208_988_800_000)))
}

@Test("dates accept several ISO forms, offsets and epoch milliseconds", .spec("EDT-08"))
func dateParsing() {
    let expectations: [(String, TimeZone, Int64)] = [
        ("2026-09-28", .gmt, 1_790_553_600_000),
        ("2026-09-28", berlin, 1_790_546_400_000),
        ("2026-9-28", .gmt, 1_790_553_600_000),
        ("2026-09-28T14:05:07.5Z", .gmt, 1_790_604_307_500),
        ("2026-09-28t14:05:07.50z", berlin, 1_790_604_307_500),
        ("2026-09-28 16:05:07.500", berlin, 1_790_604_307_500),
        ("2026-09-28T16:05:07.500+02:00", newYork, 1_790_604_307_500),
        ("2026-09-28T16:05:07.500+0200", .gmt, 1_790_604_307_500),
        ("2026-09-28T19:35:07.5+05:30", .gmt, 1_790_604_307_500),
        ("2026-09-28T06:05:07.500-08", .gmt, 1_790_604_307_500),
        ("2026-09-28T14:05:07.500 Z", .gmt, 1_790_604_307_500),
        ("2026-09-28T14:05", .gmt, 1_790_604_300_000),
        ("  2026-09-28T14:05Z  ", .gmt, 1_790_604_300_000),
        ("1790604307500", berlin, 1_790_604_307_500),
        ("-1", .gmt, -1),
        ("2024-02-29T12:00Z", .gmt, 1_709_208_000_000),
        ("2000-02-29", .gmt, 951_782_400_000),
        ("1969-12-31T23:59:59.999Z", .gmt, -1),
        ("0000-01-01T00:00:00.000Z", .gmt, -62_167_219_200_000),
    ]
    for (text, zone, ms) in expectations { #expect(parse(text, .date, zone) == .success(.date(ms)), "\(text)") }

    let invalid = [
        "", "2026", "2026-02-30", "2023-02-29", "1900-02-29", "2026-13-01", "2026-00-10", "2026-09-28T25:00",
        "2026-09-28T12:60",
        "2026-09-28T12:00:60", "2026-09-28T12:00:00.1234", "2026-09-28T12:00:00.", "2026-09-28T12", "2026-09-28X",
        "2026-09-28T12:00+25:00", "2026-09-28T12:00+2", "2026-09-28T12:00+02:0", "2026-09-28T12:00+02:00:0",
        "2026-09-28T12:00+020", "2026-09-28T12:00Z junk", "26-09-28", "2026/09/28", "2026-09-28T12:00:",
        "2026-09-28T12:00+02:61", "2026-09-28T12:00+", "2026-09-28T1200",
    ]
    for text in invalid where text != "2026" {
        #expect(parse(text, .date) == .failure(.invalidDate), "\(text)")
    }
    // A bare number is epoch milliseconds.
    #expect(parse("2026", .date) == .success(.date(2026)))
}

@Test("numbers are validated strictly with helpful errors", .spec("EDT-01", "EDT-04"))
func numberParsing() {
    #expect(parse("2147483647", .int32) == .success(.int32(.max)))
    #expect(parse("+7", .int32) == .success(.int32(7)))
    #expect(parse(" -8 ", .int32) == .success(.int32(-8)))
    #expect(parse("2147483648", .int32) == .failure(.outOfRange(.int32)))
    #expect(parse("1.5", .int32) == .failure(.invalidInteger(.int32)))
    #expect(parse("", .int32) == .failure(.invalidInteger(.int32)))
    #expect(parse("-", .int64) == .failure(.invalidInteger(.int64)))
    #expect(parse("١٢", .int64) == .failure(.invalidInteger(.int64)))
    #expect(parse("9223372036854775807", .int64) == .success(.int64(.max)))
    #expect(parse("9223372036854775808", .int64) == .failure(.outOfRange(.int64)))
    #expect(parse("1e3", .double) == .success(.double(1000)))
    #expect(parse("-inf", .double) == .success(.double(-.infinity)))
    #expect(parse("+Infinity", .double) == .success(.double(.infinity)))
    #expect(parse("abc", .double) == .failure(.invalidDouble))
    #expect(parse("0x10", .double) == .failure(.invalidDouble))
    #expect(parse("", .double) == .failure(.invalidDouble))
    #expect(parse("1e999", .double) == .failure(.outOfRange(.double)))
    #expect(parse("1.2.3", .decimal128) == .failure(.invalidDecimal))
    #expect(parse("1234567890123456789012345678901234.5", .decimal128) == .failure(.invalidDecimal))
    #expect(parse(" 1.10 ", .decimal128) == .success(decimal("1.10")))
}

@Test("other scalar types validate their syntax", .spec("EDT-01"))
func scalarParsing() {
    #expect(parse("TRUE", .bool) == .success(true))
    #expect(parse("yes", .bool) == .failure(.invalidBoolean))
    #expect(parse("65000000000000000000000G", .objectId) == .failure(.invalidObjectId))
    #expect(parse("6500", .objectId) == .failure(.invalidObjectId))
    #expect(
        parse("123E4567E89B12D3A456426614174000", .uuid) == .success(.binary(BSONBinary(subtype: 4, data: uuidBytes))))
    #expect(parse("123e4567-e89b-12d3-a456-42661417400", .uuid) == .failure(.invalidUUID))
    #expect(parse("123e4567e-89b-12d3-a456-426614174000", .uuid) == .failure(.invalidUUID))
    #expect(parse("zz3e4567e89b12d3a456426614174000", .uuid) == .failure(.invalidUUID))
    #expect(parse("AP8\nH", .binary) == .success(.binary(BSONBinary(subtype: 0, data: [0, 255, 7]))))
    #expect(parse("!!", .binary) == .failure(.invalidBase64))
    #expect(
        EditableValue.parse("AA==", as: .binary, binarySubtype: 5)
            == .success(.binary(BSONBinary(subtype: 5, data: [0]))))
    #expect(parse(" 5 , 6 ", .timestamp) == .success(.timestamp(BSONTimestamp(t: 5, i: 6))))
    for bad in ["5", "5,6,7", "-1,0", "4294967296,0", "a,b", "５,6"] {
        #expect(parse(bad, .timestamp) == .failure(.invalidTimestamp), "\(bad)")
    }
    #expect(parse("/a/xi", .regex) == .success(.regex(BSONRegex(pattern: "a", options: "ix"))))
    #expect(parse("plain", .regex) == .success(.regex(BSONRegex(pattern: "plain", options: ""))))
    for bad in ["/a", "/a/q", "/a/ii", "/"] { #expect(parse(bad, .regex) == .failure(.invalidRegex), "\(bad)") }
    // BSON stores a regex as C strings: a NUL would cut the pattern short and corrupt the rest of the document.
    for bad in ["/a\u{0}b/i", "a\u{0}b", "/ab/i\u{0}", "\u{0}"] {
        #expect(parse(bad, .regex) == .failure(.regexContainsNUL), "\(bad.debugDescription)")
    }
    #expect(EditableValue.convert(.string("a\u{0}b"), to: .regex) == .failure(.regexContainsNUL))
    #expect(parse("anything", .null) == .success(.null))
    #expect(parse("", .minKey) == .success(.minKey))
    #expect(parse("", .maxKey) == .success(.maxKey))
    #expect(parse("x", .other) == .failure(.readOnly(.other)))
    #expect(parse("{ a: NumberLong(\"5\") }", .object) == .success(obj(["a": .int64(5)])))
    #expect(parse("[1, 2]", .array) == .success(arr(1, 2)))
    #expect(parse("[1]", .object) == .failure(.invalidSyntax("Object")))
    guard case .failure(.invalidSyntax(let detail)) = parse("{ a: ", .object) else {
        Issue.record("expected a syntax error")
        return
    }
    #expect(!detail.isEmpty)
}

private typealias Conversion = (BSONValue, BSONEditType, Result<BSONValue, EditError>)

// Integers.
private let integerConversions: [Conversion] = [
    (.int32(5), .int64, .success(.int64(5))),
    (.int32(5), .double, .success(.double(5))),
    (.int32(5), .decimal128, .success(decimal("5"))),
    (.int32(5), .bool, .failure(.inexact(from: .int32, to: .bool))),
    (.int32(1), .bool, .success(true)),
    (.int32(0), .bool, .success(false)),
    (.int32(-5), .date, .success(.date(-5))),
    (.int64(42), .int32, .success(.int32(42))),
    (.int64(1 << 40), .int32, .failure(.inexact(from: .int64, to: .int32))),
    (.int64(9_007_199_254_740_993), .double, .failure(.inexact(from: .int64, to: .double))),
    (.int64(9_007_199_254_740_992), .double, .success(.double(9_007_199_254_740_992))),
    (.int64(9_007_199_254_740_993), .decimal128, .success(decimal("9007199254740993"))),
    (.int64(.min), .decimal128, .success(decimal("-9223372036854775808"))),
    (.int64(1_727_526_300_123), .date, .success(.date(1_727_526_300_123))),
]

// Doubles.
private let doubleConversions: [Conversion] = [
    (.double(42), .int32, .success(.int32(42))),
    (.double(-0.0), .int32, .success(.int32(0))),
    (.double(42.5), .int32, .failure(.inexact(from: .double, to: .int32))),
    (.double(1e20), .int64, .failure(.inexact(from: .double, to: .int64))),
    (.double(1e16), .int64, .success(.int64(10_000_000_000_000_000))),
    (.double(.nan), .int64, .failure(.inexact(from: .double, to: .int64))),
    (.double(0.1), .decimal128, .success(decimal("0.1"))),
    (.double(-0.0), .decimal128, .success(decimal("-0.0"))),
    (.double(.nan), .decimal128, .success(decimal("NaN"))),
    (.double(-.infinity), .decimal128, .success(decimal("-Infinity"))),
    (.double(1), .bool, .success(true)),
    (.double(1000), .date, .success(.date(1000))),
]

// Decimals.
private let decimalConversions: [Conversion] = [
    (decimal("1.10"), .double, .success(.double(1.1))),
    (decimal("0.1000000000000000000001"), .double, .failure(.inexact(from: .decimal128, to: .double))),
    (decimal("1E+400"), .double, .failure(.inexact(from: .decimal128, to: .double))),
    (decimal("NaN"), .double, .success(.double(.nan))),
    (decimal("-Infinity"), .double, .success(.double(-.infinity))),
    (decimal("1.50E+3"), .int32, .success(.int32(1500))),
    (decimal("1.5"), .int64, .failure(.inexact(from: .decimal128, to: .int64))),
    (decimal("1E+19"), .int64, .failure(.inexact(from: .decimal128, to: .int64))),
    (decimal("-0.00"), .int64, .success(.int64(0))),
    (decimal("NaN"), .int32, .failure(.inexact(from: .decimal128, to: .int32))),
    (decimal("5"), .decimal128, .success(decimal("5"))),
]

// Dates, ObjectIds and timestamps.
private let dateConversions: [Conversion] = [
    (.date(1_727_526_300_123), .int64, .success(.int64(1_727_526_300_123))),
    (.date(1_727_526_300_123), .double, .success(.double(1_727_526_300_123))),
    (.date(1_727_526_300_123), .decimal128, .success(decimal("1727526300123"))),
    (.date(1_727_526_300_123), .string, .success(.string("2024-09-28T12:25:00.123Z"))),
    (.date(1_727_526_300_000), .timestamp, .success(.timestamp(BSONTimestamp(t: 1_727_526_300, i: 0)))),
    (.date(1_727_526_300_123), .timestamp, .failure(.inexact(from: .date, to: .timestamp))),
    (.date(-1000), .timestamp, .failure(.inexact(from: .date, to: .timestamp))),
    (.date(5), .bool, .failure(.notConvertible(from: .date, to: .bool))),
    (.objectId(oid), .date, .success(.date(1_694_498_816_000))),
    (.objectId(oid), .string, .success(.string("650000000000000000000001"))),
    (.objectId(oid), .int32, .failure(.notConvertible(from: .objectId, to: .int32))),
    (.timestamp(BSONTimestamp(t: 7, i: 1)), .date, .success(.date(7000))),
    (.timestamp(BSONTimestamp(t: 7, i: 1)), .int64, .failure(.notConvertible(from: .timestamp, to: .int64))),
]

// Strings parse as the target type (dates in UTC).
private let stringConversions: [Conversion] = [
    (.string("42"), .int32, .success(.int32(42))),
    (.string("x"), .int32, .failure(.invalidInteger(.int32))),
    (.string("2024-09-28T12:25:00.123Z"), .date, .success(.date(1_727_526_300_123))),
    (.string("650000000000000000000001"), .objectId, .success(.objectId(oid))),
    (.string("{ a: 1 }"), .object, .success(obj(["a": 1]))),
    (.string("^a"), .regex, .success(.regex(BSONRegex(pattern: "^a", options: "")))),
    (true, .int32, .success(.int32(1))),
    (false, .decimal128, .success(decimal("0"))),
    (true, .string, .success("true")),
]

// Binary and UUID.
private let binaryConversions: [Conversion] = [
    (
        .binary(BSONBinary(subtype: 4, data: uuidBytes)), .binary,
        .success(.binary(BSONBinary(subtype: 0, data: uuidBytes)))
    ),
    (
        .binary(BSONBinary(subtype: 0, data: uuidBytes)), .uuid,
        .success(.binary(BSONBinary(subtype: 4, data: uuidBytes)))
    ),
    (.binary(BSONBinary(subtype: 0, data: [1])), .uuid, .failure(.notConvertible(from: .binary, to: .uuid))),
    (.int32(1), .binary, .failure(.notConvertible(from: .int32, to: .binary))),
    (.int32(1), .uuid, .failure(.notConvertible(from: .int32, to: .uuid))),
    (.int32(1), .timestamp, .failure(.notConvertible(from: .int32, to: .timestamp))),
    (.int32(1), .objectId, .failure(.notConvertible(from: .int32, to: .objectId))),
    (.regex(BSONRegex(pattern: "a", options: "")), .int32, .failure(.notConvertible(from: .regex, to: .int32))),
]

// Containers. Only an object keyed "0", "1", … in order is already an array; other names would be lost.
private let containerConversions: [Conversion] = [
    (obj(["0": 1, "1": 2]), .array, .success(arr(1, 2))),
    (obj([:]), .array, .success(arr())),
    (obj(["a": 1, "b": 2]), .array, .failure(.notConvertible(from: .object, to: .array))),
    (obj(["1": 1, "0": 2]), .array, .failure(.notConvertible(from: .object, to: .array))),
    (obj(["0": 1, "2": 2]), .array, .failure(.notConvertible(from: .object, to: .array))),
    (obj(["00": 1]), .array, .failure(.notConvertible(from: .object, to: .array))),
    (arr(1, 2), .object, .success(obj(["0": 1, "1": 2]))),
    (.int32(7), .array, .success(arr(7))),
    (.int32(7), .object, .failure(.notConvertible(from: .int32, to: .object))),
    (obj(["a": 1]), .string, .success("{ a: 1 }")),
    (obj(["a": 1]), .int32, .failure(.notConvertible(from: .object, to: .int32))),
]

// Code and symbols keep their source as a string, and nothing converts to `other`.
private let codeConversions: [Conversion] = [
    (.code("f()"), .string, .success("f()")),
    (.symbol("s"), .string, .success("s")),
    (.code("f()"), .int32, .failure(.notConvertible(from: .javascript, to: .int32))),
    (.code("f()"), .other, .failure(.readOnly(.other))),
    (.int32(1), .other, .failure(.readOnly(.other))),
]

// Anything becomes null, MinKey or MaxKey; null-like values become the type's default.
private let nullConversions: [Conversion] = [
    ("x", .null, .success(.null)),
    ("x", .minKey, .success(.minKey)),
    ("x", .maxKey, .success(.maxKey)),
    (.null, .int32, .success(.int32(0))),
    (.null, .string, .success("")),
    (.undefined, .date, .success(.date(1_727_526_300_123))),
    (.minKey, .bool, .success(false)),
    ("same", .string, .success("same")),
]

@Test(
    "type conversions are exact or fail", .spec("EDT-01", "EDT-08"),
    arguments: [
        integerConversions, doubleConversions, decimalConversions, dateConversions,
        stringConversions, binaryConversions, containerConversions, codeConversions, nullConversions,
    ].joined())
func conversions(value: BSONValue, type: BSONEditType, expected: Result<BSONValue, EditError>) {
    #expect(EditableValue.convert(value, to: type, nowMillis: 1_727_526_300_123) == expected)
}

@Test("default values have the requested type", .spec("EDT-01"))
func defaultValues() {
    for type in BSONEditType.menuTypes {
        let value = EditableValue.defaultValue(for: type, nowMillis: 1_000)
        #expect(BSONEditType(of: value) == type, "\(type)")
    }
    #expect(EditableValue.defaultValue(for: .other) == .null)
    #expect(EditableValue.defaultValue(for: .date, nowMillis: 1_000) == .date(1_000))
    #expect(EditableValue.defaultValue(for: .decimal128) == decimal("0"))
    guard case .objectId(let id) = EditableValue.defaultValue(for: .objectId, nowMillis: 1_700_000_000_999) else {
        Issue.record("expected an ObjectId")
        return
    }
    #expect(id.timestamp == Date(timeIntervalSince1970: 1_700_000_000))
}

@Test("dates show UTC and local time and survive a picker round trip with milliseconds", .spec("EDT-08"))
func dateHelpers() {
    let renderings = EditableValue.dateRenderings(1_727_526_300_123, localTimeZone: berlin)
    #expect(renderings.utc == "2024-09-28T12:25:00.123Z")
    #expect(renderings.local == "2024-09-28T14:25:00.123+02:00")
    #expect(renderings.localTimeZone == berlin)
    #expect(!EditableValue.dateRenderings(0).utc.isEmpty)

    for ms: Int64 in [0, 1, -1, 999, 1_727_526_300_123, -62_167_219_200_000, 253_402_300_799_999] {
        #expect(EditableValue.millis(from: EditableValue.date(fromMillis: ms)) == ms, "\(ms)")
    }
    // A picker yields whole seconds; the original milliseconds are kept.
    let picked = Date(timeIntervalSince1970: 1_800_000_000)
    #expect(EditableValue.millis(from: picked, preservingMillisecondsOf: 1_727_526_300_123) == 1_800_000_000_123)
    #expect(EditableValue.millis(from: Date(timeIntervalSince1970: -10), preservingMillisecondsOf: -1) == -9_001)
    #expect(EditableValue.millis(from: Date(timeIntervalSince1970: -10.5)) == -10_500)
    #expect(EditableValue.millis(from: Date(timeIntervalSince1970: -10.5), preservingMillisecondsOf: 5) == -10_995)
    #expect(EditableValue.millis(from: .distantFuture) > 0)
    #expect(EditableValue.currentMillis() > 1_700_000_000_000)

    // A date picked to the minute keeps the original's seconds and milliseconds, whatever seconds the picker sends.
    let original: Int64 = 1_727_526_342_123  // 12:25:42.123Z
    #expect(
        EditableValue.millis(fromPickedMinute: Date(timeIntervalSince1970: 1_800_000_000), keepingSecondsOf: original)
            == 1_800_000_042_123)
    #expect(
        EditableValue.millis(fromPickedMinute: Date(timeIntervalSince1970: 1_800_000_015.5), keepingSecondsOf: original)
            == 1_800_000_042_123)
    #expect(EditableValue.millis(fromPickedMinute: Date(timeIntervalSince1970: -30), keepingSecondsOf: -1) == -1)

    // The picker covers the years the text shows as ISO-8601; other dates stay epoch milliseconds.
    #expect(EditableValue.isPickable(-62_167_219_200_000) && EditableValue.isPickable(253_402_300_799_999))
    #expect(!EditableValue.isPickable(-62_167_219_200_001) && !EditableValue.isPickable(253_402_300_800_000))
}

@Test("every edit error explains itself")
func editErrorMessages() {
    let errors: [EditError] = [
        .invalidInteger(.int32), .outOfRange(.int32), .outOfRange(.int64), .outOfRange(.double), .invalidDouble,
        .invalidDecimal, .invalidBoolean, .invalidDate, .invalidObjectId, .invalidBase64, .invalidUUID,
        .invalidTimestamp, .invalidRegex, .invalidSyntax("x"), .inexact(from: .int64, to: .double),
        .notConvertible(from: .int32, to: .uuid), .readOnly(.other), .emptyKey, .keyContainsNUL,
        .duplicateKey("a"), .identifierLocked, .invalidOperation, .regexContainsNUL,
    ]
    #expect(Set(errors.map(\.message)).count == errors.count)
    #expect(errors.filter { $0.recoverySuggestion != nil }.count == 5)
}

// QA F-M7-10: the insert template typed a UUID field as Binary and a JavaScript field as String.
@Test("a new-document template keeps UUID and JavaScript fields' types", .spec("EDT-05"))
func templateTypes() {
    func field(_ type: FieldType?, examples: [BSONValue] = []) -> FieldSchema {
        FieldSchema(
            path: "f", components: ["f"], documentCount: 1, presence: 1,
            types: type.map { [TypeFrequency(type: $0, count: 1, fraction: 1)] } ?? [], examples: examples)
    }
    let uuid = BSONValue.binary(BSONBinary(subtype: 4, data: uuidBytes))
    #expect(BSONEditType(templateFor: field(.binary, examples: [uuid])) == .uuid)
    #expect(
        BSONEditType(templateFor: field(.binary, examples: [uuid, .binary(BSONBinary(subtype: 0, data: [1]))]))
            == .binary)
    #expect(BSONEditType(templateFor: field(.binary)) == .binary)
    #expect(BSONEditType(templateFor: field(.javascript, examples: [.code("f()")])) == .javascript)
    #expect(BSONEditType(templateFor: field(.int64)) == .int64)
    #expect(BSONEditType(templateFor: field(nil)) == .string)
    #expect(EditableValue.defaultValue(for: .javascript) == .code(""))
    #expect(BSONEditType(of: EditableValue.defaultValue(for: .uuid)) == .uuid)
}

@Test(
    "JavaScript is edited as its source; it converts to String and back, and isn't offered in the menu", .spec("EDT-01")
)
func javascriptValues() {
    #expect(EditableValue.parse(" f() ", as: .javascript) == .success(.code(" f() ")))  // exactly as typed
    #expect(EditableValue.editText(for: .code("x => 1")) == "x => 1")
    #expect(EditableValue.convert(.code("f()"), to: .string) == .success("f()"))
    #expect(EditableValue.convert("g()", to: .javascript) == .success(.code("g()")))
    #expect(BSONEditType.javascript.displayName == "JavaScript" && BSONEditType.javascript.isTextEditable)
}

@Test("a query error's position counts lines and characters, not UTF-16 units", .spec("QRY-01"))
func queryErrorPositions() {
    let error = { (offset: Int) in QueryFieldError(field: .filter, message: "x", range: offset..<offset + 1) }
    #expect(error(0).position(in: "{ a }") == (1, 1))
    #expect(error(3).position(in: "é🦬x") == (1, 3))  // é is one unit, 🦬 two
    #expect(error(8).position(in: "{\n  a:\r\nb") == (3, 1))  // "\r\n" is one line break, two units
    #expect(error(99).position(in: "ab") == (1, 3))
}
