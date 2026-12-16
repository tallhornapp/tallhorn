import BSONCore
import Foundation
import SuiteTestSupport
import Testing

private func kinds(_ text: String) -> [(ShellToken.Kind, String)] {
    let utf16 = Array(text.utf16)
    return ShellLexer.tokens(in: text).map { token in
        (token.kind, String(decoding: utf16[token.range], as: UTF16.self))
    }
}

private func expectTokens(_ text: String, _ expected: [(ShellToken.Kind, String)]) {
    let actual = kinds(text)
    #expect(actual.map(\.0) == expected.map(\.0), "\(text)")
    #expect(actual.map(\.1) == expected.map(\.1), "\(text)")
}

@Test("classifies keys, operator keys, values, functions and punctuation", .spec("QRY-02"))
func lexerClassification() {
    expectTokens(
        #"{ _id: ObjectId("65"), "q k": 'v', $gt: -5, n: new Date(), r: /a\/b/i, 10: NaN, x: foo }"#,
        [
            (.punctuation, "{"), (.key, "_id"), (.punctuation, ":"), (.function, "ObjectId"), (.punctuation, "("),
            (.string, #""65""#), (.punctuation, ")"), (.punctuation, ","), (.key, #""q k""#), (.punctuation, ":"),
            (.string, "'v'"), (.punctuation, ","), (.operatorKey, "$gt"), (.punctuation, ":"), (.number, "-5"),
            (.punctuation, ","), (.key, "n"), (.punctuation, ":"), (.keyword, "new"), (.function, "Date"),
            (.punctuation, "("), (.punctuation, ")"), (.punctuation, ","), (.key, "r"), (.punctuation, ":"),
            (.regex, #"/a\/b/i"#), (.punctuation, ","), (.key, "10"), (.punctuation, ":"), (.keyword, "NaN"),
            (.punctuation, ","), (.key, "x"), (.punctuation, ":"), (.identifier, "foo"), (.punctuation, "}"),
        ])
}

@Test("quoted operator keys, dotted keys and keys before comments", .spec("QRY-02"))
func lexerKeys() {
    expectTokens(
        #"{ "$and" /* c */ : [], a.b.c: 1, 'x' // c"# + "\n:2 }",
        [
            (.punctuation, "{"), (.operatorKey, #""$and""#), (.comment, "/* c */"), (.punctuation, ":"),
            (.punctuation, "["), (.punctuation, "]"), (.punctuation, ","), (.key, "a.b.c"), (.punctuation, ":"),
            (.number, "1"), (.punctuation, ","), (.key, "'x'"), (.comment, "// c"), (.punctuation, ":"),
            (.number, "2"), (.punctuation, "}"),
        ])
}

@Test("signs attach to adjacent numbers only", .spec("QRY-02"))
func lexerSigns() {
    expectTokens(
        "[-1, - 2, +3, -Infinity, -x]",
        [
            (.punctuation, "["), (.number, "-1"), (.punctuation, ","), (.punctuation, "-"), (.number, "2"),
            (.punctuation, ","), (.number, "+3"), (.punctuation, ","), (.punctuation, "-"), (.keyword, "Infinity"),
            (.punctuation, ","), (.punctuation, "-"), (.identifier, "x"), (.punctuation, "]"),
        ])
    expectTokens("-", [(.punctuation, "-")])
    expectTokens("-3x", [(.punctuation, "-"), (.invalid, "3x")])
}

@Test("malformed regions become invalid tokens with messages; lexing continues", .spec("QRY-02"))
func lexerInvalid() {
    let text = "{ a: \"open\n b: 1 # c: 'x\\q' d: 'bad\\x1' e: 09 }"
    let tokens = ShellLexer.tokens(in: text)
    let utf16 = Array(text.utf16)
    let invalid = tokens.filter { $0.kind == .invalid }.map {
        (String(decoding: utf16[$0.range], as: UTF16.self), $0.message)
    }
    #expect(invalid.map(\.0) == ["\"open", "#", "'bad\\x1'", "09"])
    #expect(
        invalid.map(\.1) == [
            "Unterminated string", "Unexpected character '#'", "Invalid \\x escape: expected 2 hex digits",
            "Numbers can't have leading zeros",
        ])
    #expect(tokens.contains { $0.kind == .key && utf16[$0.range] == ArraySlice("b".utf16) })
    #expect(tokens.last?.kind == .punctuation)
    #expect(kinds("/* never closed").map(\.0) == [.invalid])
    #expect(kinds("/unterminated").map(\.0) == [.invalid])
    #expect(kinds("").isEmpty)
    #expect(kinds("  \n ").isEmpty)
}

@Test("token ranges are UTF-16 offsets", .spec("QRY-02"))
func lexerRanges() {
    let tokens = ShellLexer.tokens(in: "{ \"🦬\": 名前 }")
    #expect(tokens.map(\.range) == [0..<1, 2..<6, 6..<7, 8..<10, 11..<12])
    #expect(tokens.map(\.kind) == [.punctuation, .key, .punctuation, .identifier, .punctuation])
    let token = ShellToken(kind: .comment, range: 0..<2)
    #expect(token.message == nil)
}

@Test("every non-whitespace character is covered by exactly one token", .spec("QRY-02"))
func lexerCoverage() {
    let text = #"{ a: [1, 2.5e3, 0x1F, 5n], b: "s", /*c*/ c: /r[/]/g, d: ISODate("x") } // end"#
    let tokens = ShellLexer.tokens(in: text)
    var covered = Array(repeating: 0, count: text.utf16.count)
    for token in tokens {
        for i in token.range { covered[i] += 1 }
    }
    for (i, unit) in text.utf16.enumerated() where unit != 0x20 {
        #expect(covered[i] == 1, "offset \(i)")
    }
    for pair in zip(tokens, tokens.dropFirst()) {
        #expect(pair.0.range.upperBound <= pair.1.range.lowerBound)
    }
}
