import BSONCore
import Foundation
import SuiteTestSupport
import Testing

private let parser = ShellParser(
    options: ShellParser.Options(
        now: { 1_790_000_000_123 },
        makeObjectId: { ObjectId(hex: "650000000000000000000001")! },
        makeUUID: { Array(0..<16) }
    ))

private func value(_ text: String) throws -> BSONValue { try parser.parseValue(text) }
private func document(_ text: String) throws -> BSONDocument { try parser.parseDocument(text) }

private func parseError(_ text: String) -> ShellParseError? {
    do {
        _ = try parser.parseValue(text)
        return nil
    } catch {
        return error
    }
}

// MARK: - Syntax

@Test("empty or comment-only text is an empty document or array", .spec("QRY-01"))
func emptyInput() throws {
    #expect(try document("") == BSONDocument())
    #expect(try document("  \n\t// just a comment\n/* block */ ") == BSONDocument())
    #expect(try parser.parseArray("   ") == [])
    #expect(parseError("")?.message == "Expected a value")
}

@Test("JSON and relaxed object literals parse with key order kept", .spec("QRY-01"))
func objectLiterals() throws {
    let doc = try document(#"{ "b": 1, a: 'two', $gt: true, _id: null, $$x: undefined, "": [], }"#)
    #expect(doc.keys == ["b", "a", "$gt", "_id", "$$x", ""])
    #expect(doc["a"] == .string("two"))
    #expect(doc["$gt"] == .bool(true))
    #expect(doc["_id"] == .null)
    #expect(doc["$$x"] == .undefined)
    #expect(doc[""] == .array(BSONDocument(array: [])))
    #expect(try document("{}") == BSONDocument())
    #expect(try document("{ a: { b: { c: [1, [2, {d: false}]] } } }")[path: "a.b.c.1.1.d"] == .bool(false))
}

@Test("dotted, numeric, keyword and unicode keys", .spec("QRY-01"))
func keyForms() throws {
    let doc = try document(#"{ a.b.0: 1, "x.y": 2, 10: 3, null: 4, new: 5, ünï: 6, 名前: 7, "🦬": 8, $a_1: 9 }"#)
    #expect(doc.keys == ["a.b.0", "x.y", "10", "null", "new", "ünï", "名前", "🦬", "$a_1"])
}

@Test("duplicate keys keep the last value at the first key's position")
func shellDuplicateKeys() throws {
    let doc = try document("{ a: 1, b: 2, a: 3 }")
    #expect(doc.keys == ["a", "b"])
    #expect(doc["a"] == .int32(3))
}

@Test("comments are allowed anywhere between tokens", .spec("QRY-01"))
func comments() throws {
    let doc = try document(
        """
        // leading
        { /* before key */ a /* after key */ : /* before value */ 1, // trailing
          b: [ /* in array */ 2 ] }
        /* after */
        """)
    #expect(doc == ["a": 1, "b": .array(BSONDocument(array: [2]))])
}

@Test("strings: both quotes and every JS escape", .spec("QRY-01"))
func stringEscapes() throws {
    #expect(try value(#"'it\'s "q"'"#) == .string(#"it's "q""#))
    #expect(try value(#""\n\t\r\b\f\v\0\\\/\"\a""#) == .string("\n\t\r\u{8}\u{C}\u{B}\u{0}\\/\"a"))
    #expect(try value(#""\x41\u0042\u{43}\u{1F9AC}""#) == .string("ABC🦬"))
    #expect(try value(#""\uD83E\uDDAC""#) == .string("🦬"))
    #expect(try value("\"a\\\nb\"") == .string("ab"))
    #expect(try value("\"a\\\r\nb\"") == .string("ab"))
    #expect(try value("\"a\\\rb\\\u{2028}c\"") == .string("abc"))
    #expect(try value("\"\\🦬\"") == .string("🦬"))
    #expect(try value("\"unicode ✓ 名前 🦬\"") == .string("unicode ✓ 名前 🦬"))
    #expect(try value("\"with\u{2028}separator\"") == .string("with\u{2028}separator"))
}

@Test("bad escapes and unterminated strings report precise errors", .spec("QRY-02"))
func stringErrors() throws {
    let cases: [(String, String, Range<Int>)] = [
        (#""abc"#, "Unterminated string", 0..<4),
        ("\"ab\ncd\"", "Unterminated string", 0..<3),
        (#""a\x4""#, "Invalid \\x escape: expected 2 hex digits", 2..<4),
        (#""a\u12""#, "Invalid \\u escape", 2..<4),
        (#""\u{110000}""#, "Invalid \\u escape", 1..<3),
        (#""\u{}""#, "Invalid \\u escape", 1..<3),
        (#""\uD800""#, "Lone surrogate in \\u escape", 1..<7),
        (#""\uD800\u0041""#, "Lone surrogate in \\u escape", 1..<7),
        (#""\uDC00""#, "Lone surrogate in \\u escape", 1..<7),
        (#""\12""#, "Octal escape sequences aren't allowed", 1..<3),
        ("\"\\", "Unterminated string", 0..<2),
    ]
    for (text, message, range) in cases {
        let error = try #require(parseError(text), "\(text)")
        #expect(error.message == message, "\(text)")
        #expect(error.range == range, "\(text)")
    }
}

// MARK: - Numbers

@Test("integers are int32, then int64, then double; fractions and exponents are doubles", .spec("QRY-01"))
func numberTyping() throws {
    let cases: [(String, BSONValue)] = [
        ("0", .int32(0)), ("42", .int32(42)), ("-42", .int32(-42)), ("+7", .int32(7)), ("- 3", .int32(-3)),
        ("2147483647", .int32(.max)), ("-2147483648", .int32(.min)),
        ("2147483648", .int64(2_147_483_648)), ("-2147483649", .int64(-2_147_483_649)),
        ("9007199254740993", .int64(9_007_199_254_740_993)),
        ("9223372036854775807", .int64(.max)), ("-9223372036854775808", .int64(.min)),
        ("9223372036854775808", .double(9_223_372_036_854_775_808)),
        ("1.0", .double(1)), ("1.5", .double(1.5)), (".5", .double(0.5)), ("5.", .double(5)),
        ("1e3", .double(1000)), ("1E-2", .double(0.01)), ("2.5e+2", .double(250)), ("-0.0", .double(-0.0)),
        ("1e400", .double(.infinity)), ("0.1", .double(0.1)),
        ("0x1F", .int32(31)), ("0XfF", .int32(255)), ("-0x10", .int32(-16)), ("0o17", .int32(15)),
        ("0b101", .int32(5)), ("0xFFFFFFFF", .int64(4_294_967_295)),
        ("0xFFFFFFFFFFFFFFFF", .double(18_446_744_073_709_551_615)), ("-0x8000000000000000", .int64(.min)),
        ("5n", .int64(5)), ("-5n", .int64(-5)), ("0x10n", .int64(16)),
        ("Infinity", .double(.infinity)), ("-Infinity", .double(-.infinity)), ("+Infinity", .double(.infinity)),
    ]
    for (text, expected) in cases {
        let parsed = try value(text)
        #expect(parsed == expected, "\(text)")
        #expect(parsed.typeName == expected.typeName, "\(text)")
    }
    #expect(try value("-0") == .double(-0.0))
    #expect(try value("-0x0") == .double(-0.0))
    guard case .double(let nan) = try value("NaN"), case .double(let negativeNaN) = try value("-NaN") else {
        Issue.record("NaN should be a double")
        return
    }
    #expect(nan.isNaN && negativeNaN.isNaN)
}

@Test("malformed numbers are errors")
func numberErrors() throws {
    let cases: [(String, String)] = [
        ("007", "Numbers can't have leading zeros"), ("0x", "Invalid number: expected digits after the prefix"),
        ("1e", "Invalid number: expected digits in the exponent"), ("3in", "Invalid number"),
        ("0b102", "Invalid number"), ("99999999999999999999n", "BigInt is outside the int64 range"),
        ("0x1" + String(repeating: "0", count: 40), "Number is too large"),
        ("-", "Expected a number after '-'"), ("+x", "Expected a number after '+'"),
        ("- -1", "Expected a number after '-'"),
    ]
    for (text, message) in cases {
        #expect(parseError(text)?.message == message, "\(text)")
    }
}

// MARK: - Regex, keywords, identifiers

@Test("regex literals keep the pattern source and flags", .spec("QRY-01"))
func regexLiterals() throws {
    #expect(try value("/ab+c/i") == .regex(BSONRegex(pattern: "ab+c", options: "i")))
    #expect(try value(#"/a\/b/"#) == .regex(BSONRegex(pattern: #"a\/b"#, options: "")))
    #expect(try value("/[/]x[^/]/msx") == .regex(BSONRegex(pattern: "[/]x[^/]", options: "msx")))
    #expect(try value(#"/\[/u"#) == .regex(BSONRegex(pattern: #"\["#, options: "u")))
    #expect(try document("{ name: /^Jo/i }")["name"] == .regex(BSONRegex(pattern: "^Jo", options: "i")))
    #expect(parseError("/a/g")?.message == "Unsupported regex flag 'g'; MongoDB supports i, m, s, x, l and u")
    #expect(parseError("/a/ii")?.message == "Duplicate regex flag 'i'")
    #expect(parseError("/abc")?.message == "Unterminated regular expression")
    #expect(parseError("/ab\\\nc/")?.message == "Unterminated regular expression")
    #expect(parseError("/a\u{0}b/")?.message == "Regular expressions can't contain the NUL character")
}

@Test("regex literal flags are stored sorted, as BSON requires", .spec("QRY-01"))
func regexLiteralFlagsSorted() throws {
    #expect(try value("/a/mi") == .regex(BSONRegex(pattern: "a", options: "im")))
    #expect(try value("/a/xusmli") == .regex(BSONRegex(pattern: "a", options: "ilmsux")))
    #expect(parseError("/a/mim")?.message == "Duplicate regex flag 'm'")
}

@Test("keywords, bare identifiers and unknown functions")
func keywordsAndIdentifiers() throws {
    #expect(try value("true") == .bool(true))
    #expect(try value("false") == .bool(false))
    #expect(try value("MinKey") == .minKey)
    #expect(try value("MaxKey") == .maxKey)
    #expect(try value("[MinKey, MaxKey()]") == .array(BSONDocument(array: [.minKey, .maxKey])))
    let unknown = try #require(parseError("{ a: Foo(1) }"))
    #expect(unknown.message == "Unknown function Foo")
    #expect(unknown.range == 5..<8)
    #expect(parseError("{ a: hello }")?.message == "Unexpected identifier 'hello'; put strings in quotes")
    #expect(parseError("new Foo()")?.message == "Unknown constructor Foo")
    #expect(parseError("new 5")?.message == "Expected a constructor")
    #expect(parseError("ObjectId")?.message == "Expected '(' after ObjectId")
}

// MARK: - Structure errors

@Test("syntax errors carry message, range, line and column", .spec("QRY-02"))
func syntaxErrors() throws {
    let cases: [(String, String, Range<Int>)] = [
        ("{ a 1 }", "Expected ':' after key", 4..<5),
        ("{ a: 1 b: 2 }", "Expected ',' or '}' after a value", 7..<8),
        ("{ a: 1,, }", "Unexpected ','", 7..<8),
        ("{ , }", "Unexpected ','", 2..<3),
        ("{ a: 1", "Expected '}'", 6..<6),
        ("{ a: }", "Expected a value but found '}'", 5..<6),
        ("{ a: ", "Expected a value", 5..<5),
        ("{ [: 1 }", "Expected a key or '}'", 2..<3),
        ("{ 1.5: 1 }", "Numeric keys must be plain integers; put the key in quotes", 2..<5),
        ("{ 0x1: 1 }", "Numeric keys must be plain integers; put the key in quotes", 2..<5),
        ("[1,,2]", "Unexpected ','", 3..<4),
        ("[1 2]", "Expected ',' or ']' after a value", 3..<4),
        ("[1", "Expected ']'", 2..<2),
        ("{} {}", "Unexpected '{' after the value", 3..<4),
        ("1 x", "Unexpected 'x' after the value", 2..<3),
        ("1 'x'", "Unexpected string after the value", 2..<5),
        ("1 2", "Unexpected number after the value", 2..<3),
        ("1 /x/", "Unexpected regular expression after the value", 2..<5),
        ("{ a: 1 } #", "Unexpected character '#'", 9..<10),
        ("{ a: `x` }", "Unexpected character '`'", 5..<6),
        ("{ a: 1 } /* open", "Unterminated comment", 9..<16),
        ("{ a: . }", "Unexpected character '.'", 5..<6),
        ("{ a: 🦬 }", "Unexpected character '🦬'", 5..<7),
        (":", "Expected a value but found ':'", 0..<1),
        (#"{ "a\u0000": 1 }"#, "Keys can't contain the NUL character", 2..<11),
    ]
    for (text, message, range) in cases {
        let error = try #require(parseError(text), "\(text)")
        #expect(error.message == message, "\(text)")
        #expect(error.range == range, "\(text)")
        #expect(error.offset == range.lowerBound)
    }
}

@Test("line and column are 1-based in UTF-16 units across line-ending styles", .spec("QRY-02"))
func lineAndColumn() throws {
    let error = try #require(parseError("{\n  a: 1,\r\n  b 2\r  c: 3 }"))
    #expect(error.message == "Expected ':' after key")
    #expect(error.line == 3)
    #expect(error.column == 5)
    #expect(error.description == "Expected ':' after key (line 3, column 5)")
    let emoji = try #require(parseError("{ \"🦬\": x }"))
    #expect(emoji.line == 1)
    #expect(emoji.column == 9)  // the emoji is two UTF-16 units
    let separator = try #require(parseError("[1,\u{2028}2,\u{2029}x]"))
    #expect(separator.line == 3)
    #expect(separator.column == 1)
    let manual = ShellParseError(message: "m", range: 1..<2, line: 1, column: 2)
    #expect(manual.offset == 1)
}

@Test("parseDocument and parseArray insist on their container")
func entryPointShapes() throws {
    #expect(throws: ShellParseError.self) { try parser.parseDocument("[1]") }
    #expect(throws: ShellParseError.self) { try parser.parseArray("{}") }
    do {
        _ = try parser.parseDocument("ObjectId()")
        Issue.record("expected an error")
    } catch {
        #expect(error.message == "Expected a document starting with '{'")
        #expect(error.range == 0..<8)
    }
    do {
        _ = try parser.parseDocument("{ $oid: '650000000000000000000001' }")
        Issue.record("expected an error")
    } catch {
        #expect(error.message == "Expected a document starting with '{'")
        #expect(error.range == 0..<36)
    }
    do {
        _ = try parser.parseArray("[1] x")
        Issue.record("expected an error")
    } catch {
        #expect(error.message == "Unexpected 'x' after the value")
    }
    do {
        _ = try parser.parseDocument("{ a: 1 } x")
        Issue.record("expected an error")
    } catch {
        #expect(error.range == 9..<10)
    }
    let pipeline = try parser.parseArray("[{ $match: { a: 1 } }, { $limit: 5 }, ]")
    #expect(pipeline == [.document(["$match": .document(["a": 1])]), .document(["$limit": 5])])
}

@Test("nesting deeper than BSONDocument.maxDepth is an error, not a crash")
func depthLimit() throws {
    let limit = BSONDocument.maxDepth
    let deepest = String(repeating: "[", count: limit) + String(repeating: "]", count: limit)
    let parsed = try parser.parseArray(deepest)
    #expect(parsed.count == 1)
    let arrayBytes = BSONDocument(array: parsed).bytes
    #expect((try? BSONDocument(bytes: arrayBytes)) != nil)

    let tooDeep = String(repeating: "[", count: limit + 1) + String(repeating: "]", count: limit + 1)
    let error = try #require(parseError(tooDeep))
    #expect(error.message == "Nesting is too deep (the limit is \(limit) levels)")
    #expect(error.range == limit..<limit + 1)

    let objects = String(repeating: "{a:", count: 10_000)
    #expect(parseError(objects)?.message.hasPrefix("Nesting is too deep") == true)
    let calls = String(repeating: "Code('x', ", count: 10_000)
    #expect(parseError(calls)?.message.hasPrefix("Nesting is too deep") == true)
}

// QA F-M11-5: strings without escapes take a fast path; it must read exactly what the slow one does.
@Test("strings read the same with or without escapes, ASCII or not, and lone surrogates are still refused")
func stringFastPath() throws {
    let document = try ShellParser().parseDocument(
        #"{ "plain": "abc", 'single': 'x"y', "é🦬": "é🦬", "esc": "a\nbé", "": "" }"#)
    #expect(document["plain"] == "abc" && document["single"] == #"x"y"#)
    #expect(document["é🦬"] == "é🦬" && document["esc"] == "a\nbé" && document[""] == "")
    #expect(throws: ShellParseError.self) { _ = try ShellParser().parseDocument(#"{ a: "\uD800" }"#) }
    #expect(throws: ShellParseError.self) { _ = try ShellParser().parseDocument("{ a: \"open }") }
}
