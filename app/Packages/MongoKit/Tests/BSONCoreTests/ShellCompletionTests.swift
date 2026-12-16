import BSONCore
import SuiteTestSupport
import Testing

/// `|` marks the cursor.
private func context(_ marked: String) -> ShellCompletionContext {
    let cursor = marked.utf16.firstIndex(of: 0x7C).map { marked.utf16.distance(from: marked.utf16.startIndex, to: $0) }
    return ShellCompletion.context(in: marked.replacing("|", with: ""), cursor: cursor ?? marked.utf16.count)
}

@Test("key position inside nested objects reports the enclosing path", .spec("QRY-03"))
func completionKeyPaths() {
    let root = context("{ |")
    #expect(root.position == .key)
    #expect(root.path == [])
    #expect(root.key == nil)
    #expect(root.partial == "")
    #expect(root.replacementRange == 2..<2)

    let nested = context("{ a: { b: { |")
    #expect(nested.position == .key)
    #expect(nested.path == ["a", "b"])
    #expect(nested.fieldPath == ["a", "b"])

    let afterComma = context("{ a: 1, na|")
    #expect(afterComma.position == .key)
    #expect(afterComma.partial == "na")
    #expect(afterComma.replacementRange == 8..<10)

    let closedSibling = context("{ a: { x: 1 }, b: { |")
    #expect(closedSibling.path == ["b"])

    let inArray = context("{ items: [ { |")
    #expect(inArray.position == .key)
    #expect(inArray.path == ["items"])

    let operators = context("{ $and: [ { age: { $elemMatch: { v|")
    #expect(operators.path == ["$and", "age", "$elemMatch"])
    #expect(operators.fieldPath == ["age"])
    #expect(operators.partial == "v")

    let midWord = context("{ na|me: 1 }")
    #expect(midWord.position == .key)
    #expect(midWord.partial == "na")
}

@Test("value position names the key being valued", .spec("QRY-03"))
func completionValues() {
    let simple = context("{ status: |")
    #expect(simple.position == .value)
    #expect(simple.key == "status")
    #expect(simple.path == [])
    #expect(simple.fieldPath == ["status"])

    let typed = context("{ _id: Obj|")
    #expect(typed.position == .value)
    #expect(typed.partial == "Obj")
    #expect(typed.key == "_id")

    let op = context("{ age: { $gt: |")
    #expect(op.position == .value)
    #expect(op.path == ["age"])
    #expect(op.key == "$gt")
    #expect(op.fieldPath == ["age"])

    let list = context("{ status: { $in: [ 'a', |")
    #expect(list.position == .value)
    #expect(list.path == ["status", "$in"])
    #expect(list.key == nil)
    #expect(list.fieldPath == ["status"])

    let topLevel = context("|")
    #expect(topLevel.position == .value)
    #expect(topLevel.path == [])

    let call = context("{ d: ISODate(|")
    #expect(call.position == .value)
    #expect(call.path == ["d"])

    let afterNew = context("{ d: new Da|")
    #expect(afterNew.position == .value)
    #expect(afterNew.partial == "Da")

    let afterCall = context("{ d: ISODate('x')|")
    #expect(afterCall.position == .none)

    let negative = context("{ n: -|")
    #expect(negative.position == .value)
}

@Test("strings: quoted keys and values report the typed text", .spec("QRY-03"))
func completionStrings() {
    let value = context(#"{ name: "Jo|"#)
    #expect(value.position == .value)
    #expect(value.isInString)
    #expect(value.partial == "Jo")
    #expect(value.key == "name")
    #expect(value.replacementRange == 9..<11)

    let closedValue = context(#"{ name: "Jo|hn" }"#)
    #expect(closedValue.isInString)
    #expect(closedValue.partial == "Jo")

    let key = context(#"{ "na|"#)
    #expect(key.position == .key)
    #expect(key.isInString)
    #expect(key.partial == "na")

    let quotedKeyPath = context(#"{ "a b": { 'c': { |"#)
    #expect(quotedKeyPath.path == ["a b", "c"])

    let afterString = context(#"{ name: "John"|"#)
    #expect(afterString.position == .none)
    #expect(!afterString.isInString)
}

@Test("no completion inside comments or regexes, or where only a comma fits", .spec("QRY-03"))
func completionNone() {
    #expect(context("{ a: 1 // note|").position == .none)
    #expect(context("{ a: 1 // note|\n").position == .none)
    #expect(context("{ a: 1 /* no|te */").position == .none)
    #expect(context("{ a: /ab|c/ }").position == .none)
    #expect(context("{ a: /ab|").position == .none)
    #expect(context("{ a: 1 |").position == .none)
    #expect(context("{ a |").position == .none)
    #expect(context("{ a: 1 /* x */ |").position == .none)
    #expect(context("{ a: 1 } |").position == .value)
}

@Test("tolerates malformed text, unbalanced brackets and out-of-range cursors", .spec("QRY-03"))
func completionTolerance() {
    let closedTooMuch = context("{ a: 1 } ] ) } { |")
    #expect(closedTooMuch.position == .key)
    #expect(closedTooMuch.path == [])

    let mismatched = context("{ a: [ { b: 1 ) , |")
    #expect(mismatched.position == .key)
    #expect(mismatched.path == ["a"])

    let numericKey = context("{ 10: { |")
    #expect(numericKey.path == ["10"])

    let garbage = context("{ a: # |")
    #expect(garbage.position == .value)

    let beyond = ShellCompletion.context(in: "{ a", cursor: 99)
    #expect(beyond.position == .key)
    #expect(beyond.partial == "a")
    let before = ShellCompletion.context(in: "{ a", cursor: -3)
    #expect(before.position == .value)
    #expect(before.replacementRange == 0..<0)

    let manual = ShellCompletionContext(position: .key, replacementRange: 0..<0)
    #expect(manual.path.isEmpty && manual.key == nil && manual.partial.isEmpty && !manual.isInString)
}
