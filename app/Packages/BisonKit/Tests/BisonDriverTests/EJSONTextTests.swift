import BSONCore
import MongoCore
import SuiteTestSupport
import Testing

@testable import BisonDriver

private func explanation(_ text: String) -> String? {
    do {
        _ = try EJSONText.document(from: text)
        return nil
    } catch {
        return EJSONText.explanation(of: error, in: text)
    }
}

// QA F-M7-8: invalid raw text said only "The Extended JSON isn't valid".
@Test("a raw text that doesn't parse says where, by line and column", .spec("EDT-02"))
func parseExplanations() {
    #expect(
        explanation("{\n  \"a\": 1,\n  \"b\": x\n}")
            == "Line 3, column 8: expected a value: text in double quotes, a number, true, false or null.")
    #expect(explanation("{\n  \"a\": 1,\n}") == "Line 3, column 1: there's a comma with nothing after it.")
    #expect(explanation("{\n  \"a\": \n}") == "Line 3, column 1: a value is missing.")
    #expect(explanation("{\n  \"a\": 1\n  \"b\": 2\n}") == "Line 3, column 3: unexpected “\"”.")
    #expect(explanation("{\n  \"a\": [1, 2}") == "Line 2, column 13: unexpected “}”.")
    #expect(
        explanation("{\n  \"a\": {\n")
            == "The text ends before the document does. Is a closing bracket or quote missing?")
    #expect(explanation(#"{"a": {"$oid": "zz"}}"#) == #"Invalid input string "zz", looking for OID"#)
    #expect(explanation(#"{"a": 1}"#) == nil)
}

@Test("the place a raw text stopped parsing, in UTF-16 for the editor to mark", .spec("EDT-02"))
func parseErrorOffsets() {
    func offset(_ text: String) -> Int? {
        do {
            _ = try EJSONText.document(from: text)
            return nil
        } catch {
            return EJSONText.errorOffset(of: error, in: text)
        }
    }
    #expect(offset("{\n  \"a\": 1,\n  \"b\": x\n}") == 19)  // the x
    // "é" is 2 bytes and "🦬" 4, but 1 and 2 UTF-16 units: the offset counts what a text view does ({"é🦬": x → 8).
    #expect(offset("{\"é🦬\": x}") == 8)
    #expect(offset("{\n  \"a\": {\n") == 11)  // ends too soon: the end of the text
    #expect(offset(#"{"a": {"$oid": "zz"}}"#) == nil)  // a value problem has no place
}

@Test("a byte offset reads as a line and a column in characters", .spec("EDT-02"))
func textPlaces() {
    #expect(TextPlace(utf8Offset: 0, in: "{x") == TextPlace(line: 1, column: 1, character: "{"))
    // "é" and "🦬" are 2 and 4 bytes but one column each.
    #expect(TextPlace(utf8Offset: 6, in: "é🦬x") == TextPlace(line: 1, column: 3, character: "x"))
    #expect(TextPlace(utf8Offset: 6, in: "a\r\nb\nc!") == TextPlace(line: 3, column: 2, character: "!"))
    #expect(TextPlace(utf8Offset: 2, in: "a\rb") == TextPlace(line: 2, column: 1, character: "b"))
    #expect(TextPlace(utf8Offset: 1, in: "a b") == TextPlace(line: 1, column: 2, character: nil))  // a space
    #expect(TextPlace(utf8Offset: 99, in: "ab\n") == TextPlace(line: 2, column: 1, character: nil))  // past the end
    #expect(TextPlace(utf8Offset: -5, in: "ab") == TextPlace(line: 1, column: 1, character: "a"))
}

@Test("the raw editor's text has a field per line and parses back to the same document", .spec("EDT-02"))
func indentedEditorText() throws {
    let document: BSONDocument = ["_id": 1, "name": "Ann", "price": 15.0, "tags": .array(BSONDocument(array: ["a"]))]
    let text = EJSONText.indentedString(document)
    #expect(text == "{\n  \"_id\": 1,\n  \"name\": \"Ann\",\n  \"price\": 15.0,\n  \"tags\": [\"a\"]\n}")
    #expect(try EJSONText.document(from: text).bytes == document.bytes)
    #expect(EJSONText.indentedString(document, canonical: true).contains(#""_id": { "$numberInt": "1" },"#))
}
