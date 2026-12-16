import BSONCore
import Foundation
import SuiteTestSupport
import Testing

// A C string can't hold NUL: written as is, it would end the pattern early and every later field would be read
// from the wrong offset (the review's M11: the diff then unset every field after the regex).

@Test("a regex with NUL in its pattern or options can't be encoded into a document")
func regexWithNulIsRefused() {
    for regex in [BSONRegex(pattern: "a\u{0}b", options: "i"), BSONRegex(pattern: "a", options: "i\u{0}m")] {
        #expect(throws: BSONError.self) {
            _ = try BSONDocument([("r", .regex(regex)), ("after", .int32(1)), ("last", .string("kept"))])
        }
    }
}

@Test("documents built from elements always read back as valid BSON, regexes included")
func builtDocumentsAreValid() throws {
    let document = try BSONDocument([
        ("r", .regex(BSONRegex(pattern: "^a.*b$", options: "imx"))), ("after", .int32(1)),
        ("nested", .document(try BSONDocument([("r", .regex(BSONRegex(pattern: "", options: "")))]))),
        ("last", .string("a\u{0}string may hold NUL")),
    ])
    let reread = try BSONDocument(bytes: document.bytes)
    #expect(reread.keys == ["r", "after", "nested", "last"])
    #expect(reread["last"] == .string("a\u{0}string may hold NUL"))
}

@Test("regex values with NUL still compare and hash by their content")
func regexWithNulCompares() {
    let a = BSONValue.regex(BSONRegex(pattern: "a\u{0}", options: ""))
    let b = BSONValue.regex(BSONRegex(pattern: "a\u{0}", options: ""))
    #expect(a == b)
    #expect(a.hashValue == b.hashValue)
    #expect(a != .regex(BSONRegex(pattern: "a", options: "")))
}
