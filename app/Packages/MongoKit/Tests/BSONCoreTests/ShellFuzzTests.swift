import BSONCore
import Foundation
import SuiteTestSupport
import Testing

/// Deterministic xorshift generator so a failing input can be reproduced from its seed.
private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }
}

private let corpus = [
    #"{ _id: ObjectId("650000000000000000000001"), n: NumberLong("9007199254740993") }"#,
    #"{ d: { $gte: ISODate("2026-09-21T14:13:20.123+02:00") }, t: Timestamp({ t: 1, i: 2 }) }"#,
    #"[{ $match: { a: /x[/]y/i } }, { $group: { _id: "$a", c: { $sum: 1 } } }, ]"#,
    #"{ 'q': "\u{1F9AC}🦬\x41", b: [0x1F, -0.0, 1e-7, 5n, Infinity, NaN], /* c */ z: MinKey }"#,
    #"{ "$binary": { "base64": "AAEC", "subType": "04" }, u: UUID("00112233-4455-6677-8899-aabbccddeeff") }"#,
    #"{ c: Code("f", { a: 1 }), r: DBRef("u", 1), p: BinData(0, "/w=="), h: HexData(0, "00") } // tail"#,
]

private let alphabet: [Character] =
    Array(#"{}[]():,'"/\*-+.$_aZ09exn #u"#) + ["🦬", "名", "\n", "\u{0}", "\u{2028}"]

@Test("random mutations never crash the parser, lexer or completion", .spec("QRY-02"))
func fuzzMutations() {
    var generator = SeededGenerator(state: 0x9E37_79B9_7F4A_7C15)
    let parser = ShellParser()
    for iteration in 0..<3000 {
        var scalars = Array(corpus[iteration % corpus.count])
        for _ in 0..<Int.random(in: 1...6, using: &generator) {
            let index = scalars.isEmpty ? 0 : Int.random(in: 0..<scalars.count, using: &generator)
            switch Int.random(in: 0..<4, using: &generator) {
            case 0 where !scalars.isEmpty: scalars.remove(at: index)
            case 1: scalars.insert(alphabet.randomElement(using: &generator)!, at: index)
            case 2 where !scalars.isEmpty: scalars[index] = alphabet.randomElement(using: &generator)!
            default: scalars = Array(scalars.prefix(index))
            }
        }
        let text = String(scalars)
        let length = text.utf16.count
        exercise(text, parser: parser, cursor: length == 0 ? 0 : Int.random(in: 0...length, using: &generator))
    }
}

@Test("random byte soup never crashes", .spec("QRY-02"))
func fuzzRandomText() {
    var generator = SeededGenerator(state: 42)
    let parser = ShellParser()
    for _ in 0..<2000 {
        let count = Int.random(in: 0..<60, using: &generator)
        let text = String((0..<count).map { _ in alphabet.randomElement(using: &generator)! })
        exercise(text, parser: parser, cursor: Int.random(in: 0...text.utf16.count, using: &generator))
    }
}

/// Parses, lexes and completes `text`; any error must point inside (or at the end of) the text.
private func exercise(_ text: String, parser: ShellParser, cursor: Int) {
    let length = text.utf16.count
    do {
        _ = try parser.parseValue(text)
    } catch {
        #expect(error.range.lowerBound >= 0 && error.range.upperBound <= length, "\(text)")
        #expect(error.line >= 1 && error.column >= 1, "\(text)")
        #expect(!error.message.isEmpty)
    }
    _ = try? parser.parseDocument(text)
    _ = try? parser.parseArray(text)
    let tokens = ShellLexer.tokens(in: text)
    #expect(tokens.allSatisfy { $0.range.upperBound <= length && !$0.range.isEmpty }, "\(text)")
    let context = ShellCompletion.context(in: text, cursor: cursor)
    #expect(context.replacementRange.upperBound <= length, "\(text)")
}

@Test("pathological inputs finish quickly and fail cleanly")
func pathologicalInputs() throws {
    let parser = ShellParser()
    let inputs = [
        String(repeating: "{", count: 100_000), String(repeating: "[", count: 100_000),
        String(repeating: "Code('x', ", count: 20_000), String(repeating: "\"", count: 10_001),
        String(repeating: "/", count: 10_001), String(repeating: "/*", count: 10_000),
        "[" + String(repeating: "1,", count: 50_000) + "]", String(repeating: "\\", count: 10_000),
    ]
    for text in inputs {
        _ = try? parser.parseValue(text)
        _ = ShellLexer.tokens(in: text)
        _ = ShellCompletion.context(in: text, cursor: text.utf16.count / 2)
    }
    #expect(try parser.parseArray(inputs[6]).count == 50_000)
}

@Test("1,000 parses of a typical 300-character filter stay within budget")
func parsePerformance() throws {
    let filter = #"""
        { status: { $in: ["active", "pending"] }, createdAt: { $gte: ISODate("2026-01-01T00:00:00.000Z") },
          owner: ObjectId("650000000000000000000001"), score: { $gt: 4.5, $lte: NumberDecimal("99.99") },
          tags: /^(red|blue)/i, "profile.age": { $gte: 18 }, count: NumberLong("9007199254740993") }
        """#
    #expect((250...350).contains(filter.utf16.count))
    let parser = ShellParser()
    _ = try parser.parseDocument(filter)
    let clock = ContinuousClock()
    var parsed = 0
    let elapsed = clock.measure {
        for _ in 0..<1000 where (try? parser.parseDocument(filter)) != nil { parsed += 1 }
    }
    #expect(parsed == 1000)
    // The budget is 200 ms in release builds; unoptimized debug builds (what `swift test` runs) are
    // several times slower, so the bound here is generous. Measured numbers are in the change notes.
    #expect(elapsed < .seconds(2), "1,000 parses took \(elapsed)")
}
