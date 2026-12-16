import BSONCore
import BisonDomain
import BisonTestSupport
import Foundation
import SuiteCore
import SuiteTestSupport
import Synchronization
import Testing

@testable import BisonScript

/// 2026-09-28T12:34:56Z.
private let noon: Int64 = 1_790_598_896_000

private func seeded(_ documents: [BSONDocument], in collection: String) async throws -> Harness {
    let harness = try await Harness()
    _ = try await harness.client.insert(documents, into: MongoNamespace(database: "qa_shop", collection: collection))
    return harness
}

private func stored(_ harness: Harness, _ collection: String) async throws -> [BSONDocument] {
    try await harness.client.find(
        FindQuery(filter: [:], limit: 100), in: MongoNamespace(database: "qa_shop", collection: collection)
    ).documents
}

// MARK: Dates (M28)

@Test("ISODate reads text like single statements: no offset is UTC, with T, t or a space", .spec("QRY-10"))
func isoDateMatchesStatements() async throws {
    let harness = try await Harness()
    let result = try await harness.run(
        """
        [ISODate("2026-09-28 12:34:56"), ISODate("2026-09-28t12:34:56"), ISODate("2026-09-28T14:34:56+02:00"),
         ISODate("2026-09-28"), ISODate(0)]
        """)
    #expect(
        result
            == .value(
                .array(
                    BSONDocument(array: [
                        .date(noon), .date(noon), .date(noon), .date(noon - (12 * 3_600 + 34 * 60 + 56) * 1_000),
                        .date(0),
                    ]))))
    let invalid = await #expect(throws: ScriptError.self) { _ = try await harness.run(#"ISODate("next tuesday")"#) }
    #expect(invalid?.message.contains("Invalid date") == true && invalid?.line == 1)
}

@Test("Date(\"…\") without new reads its text like statements; new Date stays JavaScript's", .spec("QRY-10"))
func dateWithoutNew() async throws {
    let harness = try await Harness()
    let result = try await harness.run(
        """
        class Stamp extends Date {}
        const parts = [Date("2026-09-28 12:34:56"), typeof Date(), Date() instanceof Date, new Date(5).getTime(),
          new Stamp(7) instanceof Date, new Date(0).constructor === Date, typeof Date.now(), Date.UTC(1970, 0, 2)];
        parts
        """)
    #expect(
        result
            == .value(
                .array(
                    BSONDocument(array: [
                        .date(noon), "object", true, .int32(5), true, true, "number", .int32(86_400_000),
                    ]))))
    let error = await #expect(throws: ScriptError.self) { _ = try await harness.run("Date(2026, 1)") }
    #expect(error?.message.contains("Date() without new") == true)
}

// MARK: Key order (M29)

@Test("documents keep their key order when written back, even with integer-like keys", .spec("QRY-10"))
func keyOrderSurvivesWrites() async throws {
    let original: BSONDocument = [
        "_id": 1, "b": 1, "10": 2, "a": 3, "2": 4, "nested": ["z": 1, "1": 2, "y": 3],
    ]
    let harness = try await seeded([original], in: "ordered")
    _ = try await harness.run(
        """
        const d = db.ordered.findOne({});
        db.ordered_copy.insertOne(d);
        const spread = { ...d, extra: true };
        delete spread.a;
        spread.a = 5;
        db.ordered_spread.insertOne(spread);
        print(d);
        """)
    let copy = try #require(try await stored(harness, "ordered_copy").first)
    #expect(copy.keys == ["_id", "b", "10", "a", "2", "nested"])
    #expect(copy["nested"]?.asDocument?.keys == ["z", "1", "y"])
    // A spread copy keeps the order it came with; keys added later follow, in JavaScript's order.
    let spread = try #require(try await stored(harness, "ordered_spread").first)
    #expect(spread.keys == ["_id", "b", "10", "a", "2", "nested", "extra"])
    let printed = harness.output.first?.filter { !$0.isWhitespace }
    #expect(printed?.contains(#"_id:1,b:1,"10":2,a:3,"2":4"#) == true, "\(harness.output)")
}

// MARK: Whole-number doubles (L33)

/// Whole doubles (zero, -0, Int32-sized, past 2⁵³ and past Int64), a fraction, NaN, and the integer types beside them.
private let numbers: BSONDocument = [
    "_id": 1, "zero": .double(0), "five": .double(5), "big": .double(3e9), "huge": .double(1e20),
    "negativeZero": .double(-0.0), "frac": .double(2.5), "nan": .double(.nan), "int": .int32(5), "long": .int64(5),
    "list": .array(BSONDocument(array: [.double(1), .int32(2), .double(3), .int32(4)])),
]

@Test("whole-number doubles are Double objects that compute, compare and print like numbers", .spec("QRY-10"))
func wholeDoublesWorkLikeNumbers() async throws {
    let harness = try await seeded([numbers], in: "numbers")
    _ = try await harness.run(
        """
        const d = db.numbers.findOne({});
        print(typeof d.five, d.five instanceof Double, typeof d.frac, typeof d.int);
        print(d.five + 1, d.five * 2, d.five - d.big, d.five / 2, -d.five, d.five % 3, d.five ** 2);
        print(d.five > 4, d.five < 5, d.five >= 5, d.five == 5, d.zero < d.five, Math.max(d.five, 1), Number(d.zero) === 0);
        print(d.five.toFixed(1), d.five.toPrecision(3), d.huge.toExponential(1), d.five.toString(2), String(d.big), `${d.five}`);
        print(d.five, d.negativeZero, d.huge, JSON.stringify({ five: d.five, zero: d.zero }), [d.zero, d.five].join("|"));
        print(d.list.slice().sort((a, b) => b - a).join(","), d.list.reduce((a, b) => a + b, 0), d.five.valueOf() === 5);
        """)
    #expect(
        harness.output == [
            "object true number number",
            "6 10 -2999999995 2.5 -5 2 25",
            "true false true true true 5 true",
            "5.0 5.00 1.0e+20 101 3000000000 5",
            #"5 0 100000000000000000000 {"five":5,"zero":0} 0|5"#,
            "4,3,2,1 10 true",
        ])
}

@Test(
    "whole-number doubles stay doubles wherever a script moves them; NumberInt and new numbers follow their own types",
    .spec("QRY-10"))
func wholeDoublesKeepTheirTypeWhenMoved() async throws {
    let harness = try await seeded([numbers], in: "numbers")
    _ = try await harness.run(
        """
        const d = db.numbers.findOne({});
        db.copies.insertOne({ ...d, _id: "copy" });
        db.copies.insertOne({ ...d, ...{ _id: "spread", int: d.five, five: d.int } });
        const list = d.list.slice();
        const first = list.shift();
        list.splice(1, 0, first);
        db.copies.insertOne({
          _id: "moved", list, sorted: d.list.slice().sort((a, b) => b - a), odd: d.list.filter((n) => n % 2 === 1),
          reversed: d.list.slice().reverse(), copied: { inner: d.zero, again: d.negativeZero },
        });
        db.copies.insertOne({
          _id: "converted", fromDouble: NumberInt(d.five), fromNumber: NumberInt(7), sum: d.five + 1,
          kept: Double(d.five + 1), long: NumberLong(d.big), int32: Int32(d.zero),
        });
        """)
    let copies = try await stored(harness, "copies")
    let copy = try #require(copies.first { $0["_id"] == "copy" })
    #expect(copy.keys == numbers.keys)
    #expect(Array(copy.dropFirst()).map(\.value) == Array(numbers.dropFirst()).map(\.value))
    #expect(copy["negativeZero"].map { if case .double(let d) = $0 { d.sign == .minus } else { false } } == true)
    let spread = try #require(copies.first { $0["_id"] == "spread" })
    #expect(spread["int"] == .double(5) && spread["five"] == .int32(5) && spread["zero"] == .double(0))
    let moved = try #require(copies.first { $0["_id"] == "moved" })
    func list(_ values: BSONValue...) -> BSONValue { .array(BSONDocument(array: values)) }
    #expect(moved["list"] == list(.int32(2), .double(1), .double(3), .int32(4)))
    #expect(moved["sorted"] == list(.int32(4), .double(3), .int32(2), .double(1)))
    #expect(moved["odd"] == list(.double(1), .double(3)))
    #expect(moved["reversed"] == list(.int32(4), .double(3), .int32(2), .double(1)))
    #expect(moved["copied"] == .document(["inner": .double(0), "again": .double(-0.0)]))
    // An explicit conversion always wins; plain arithmetic gives a plain number, as in mongosh.
    let converted = try #require(copies.first { $0["_id"] == "converted" })
    #expect(converted["fromDouble"] == .int32(5) && converted["fromNumber"] == .int32(7))
    #expect(converted["sum"] == .int32(6) && converted["kept"] == .double(6))
    #expect(converted["long"] == .int64(3_000_000_000) && converted["int32"] == .int32(0))
}

@Test("whole-number doubles reach scripts as Double objects, other doubles as numbers", .spec("QRY-10"))
func doublesAsJavaScript() {
    func source(_ number: Double) -> String { ScriptSyntax.render(.double(number)) }
    #expect(source(5) == "Double(5)")
    #expect(source(0) == "Double(0)")
    #expect(source(-0.0) == "Double(-0)")
    #expect(source(4e18) == "Double(4000000000000000000)")
    #expect(source(1e20) == "Double(1e+20)")
    #expect(source(-1e300) == "Double(-1e+300)")
    #expect(source(2.5) == "2.5")
    #expect(source(1e-7) == "1e-07")
    #expect(source(.nan) == "NaN")
    #expect(source(-.infinity) == "-Infinity")
    // Only a document whose key order JavaScript would change carries it; nothing else is recorded.
    #expect(ScriptSyntax.render(["a": .double(5), "b": .double(5.5)]) == #"{"a": Double(5), "b": 5.5}"#)
    #expect(ScriptSyntax.render(["2": 1, "a": .double(2)]) == #"__doc({"2": 1, "a": Double(2)}, ["2", "a"])"#)
    #expect(ScriptSyntax.render(.array(BSONDocument(array: [.double(1), 2]))) == "[Double(1), 2]")
    #expect(
        ScriptSyntax.render(.codeWithScope(code: "f()", scope: ["n": .double(1)])) == #"Code("f()", {"n": Double(1)})"#)
}
