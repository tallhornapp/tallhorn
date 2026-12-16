import BSONCore
import BisonDomain
import SuiteTestSupport
import Testing

private let list: BSONDocument = ["list": arr(.int64(5), .int32(6), .int64(7))]

private func restored(_ values: BSONValue...) -> BSONValue? {
    IntegerWidths.restoring(["list": .array(BSONDocument(array: values))], like: list)["list"]
}

@Test("deleting or inserting array elements never moves an integer width onto another element", .spec("EDT-02"))
func widthsFollowArrayElements() {
    // Deleting the first element: 6 was an Int32 and stays one; 7 is still an Int64.
    #expect(restored(.int32(6), .int32(7)) == arr(.int32(6), .int64(7)))
    // Deleting the middle element.
    #expect(restored(.int32(5), .int32(7)) == arr(.int64(5), .int64(7)))
    // Inserting at the front: the new element keeps the width it was typed with.
    #expect(restored(.int32(1), .int32(5), .int32(6), .int32(7)) == arr(.int32(1), .int64(5), .int32(6), .int64(7)))
    // Moving the last element to the front.
    #expect(restored(.int32(7), .int32(5), .int32(6)) == arr(.int64(7), .int64(5), .int32(6)))
}

@Test("an element edited in place keeps its width; a run of a different length doesn't guess", .spec("EDT-02"))
func widthsForEditedElements() {
    #expect(restored(.int32(9), .int32(6), .int32(7)) == arr(.int64(9), .int32(6), .int64(7)))
    #expect(restored(.int32(5), .int32(6), .int32(8)) == arr(.int64(5), .int32(6), .int64(8)))
    // Two elements replaced by three: none of the new ones takes a width from an old one.
    #expect(
        restored(.int32(1), .int32(2), .int32(3), .int32(7)) == arr(.int32(1), .int32(2), .int32(3), .int64(7)))
    #expect(restored() == arr())
    #expect(restored("text", .int32(6)) == arr("text", .int32(6)))
    // Arrays without an Int64 or a Double have nothing to restore and stay exactly as parsed.
    let plain = IntegerWidths.restoring(["l": arr(.int32(1), "x")], like: ["l": arr(.int32(2), "x")])
    #expect(plain == ["l": arr(.int32(1), "x")])
}

@Test("sub-documents in arrays are matched by value too, and restored inside", .spec("EDT-02"))
func widthsInsideArrayDocuments() {
    let original: BSONDocument = [
        "items": arr(obj(["n": .int64(1)]), obj(["n": .int32(2)]), obj(["n": .int64(3), "tag": "x"]))
    ]
    let edited: BSONDocument = [
        "items": arr(obj(["n": .int32(2)]), obj(["n": .int32(3), "tag": "y"]))
    ]
    // The first item was deleted: {n: 2} matches the old second item (Int32), and the edited third item keeps its
    // Int64 `n` even though its tag changed.
    #expect(
        IntegerWidths.restoring(edited, like: original) == [
            "items": arr(obj(["n": .int32(2)]), obj(["n": .int64(3), "tag": "y"]))
        ])
}

@Test(
    "long arrays line up by value without a quadratic table, and guess by position only at equal length",
    .spec("EDT-02"))
func widthsForLongArrays() {
    let count = 2_000
    let original: BSONDocument = ["big": .array(BSONDocument(array: (0..<count).map { .int64(Int64($0)) }))]
    func restore(_ values: [BSONValue]) -> BSONValue? {
        IntegerWidths.restoring(["big": .array(BSONDocument(array: values))], like: original)["big"]
    }
    // A single deletion still lines up the rest.
    var deleted = (0..<count).map { BSONValue.int32(Int32($0)) }
    deleted.remove(at: 10)
    var expected = (0..<count).map { BSONValue.int64(Int64($0)) }
    expected.remove(at: 10)
    #expect(restore(deleted) == .array(BSONDocument(array: expected)))
    // Everything shifted by one (too many pairs to compare one by one): values still find their element.
    let shifted = (0..<count).map { BSONValue.int32(Int32($0 + 1)) }
    #expect(restore(shifted) == .array(BSONDocument(array: (0..<count).map { .int64(Int64($0 + 1)) })))
    // All new values: matched by position when the length is the same, left alone otherwise.
    let replaced = (0..<count).map { BSONValue.int32(Int32(10_000 + $0)) }
    #expect(restore(replaced) == .array(BSONDocument(array: (0..<count).map { .int64(Int64(10_000 + $0)) })))
    let shorter = Array(replaced.prefix(1_500))
    #expect(restore(shorter) == .array(BSONDocument(array: shorter)))
}

@Test("arrays inside arrays are matched by value and restored inside", .spec("EDT-02"))
func widthsInsideNestedArrays() {
    let original: BSONDocument = ["grid": arr(arr(.int64(1), .int32(2)), arr(.int64(3)))]
    // The first row was deleted; [3] matches the old second row whatever its width.
    let edited: BSONDocument = ["grid": arr(arr(.int32(3)))]
    #expect(IntegerWidths.restoring(edited, like: original) == ["grid": arr(arr(.int64(3)))])
}

@Test("field names match by bytes when restoring widths", .spec("EDT-02"))
func widthsMatchFieldNamesByBytes() throws {
    let composed = "Caf\u{E9}"
    let decomposed = "Cafe\u{301}"
    let original = try BSONDocument([(composed, .int64(1)), (decomposed, .int32(2))])
    let edited = try BSONDocument([(composed, .int32(1)), (decomposed, .int32(2))])
    #expect(IntegerWidths.restoring(edited, like: original) == original)
}

@Test(
    "a whole number typed where a Double was stays a Double; a Double typed over an integer changes it", .spec("EDT-02")
)
func doublesStayDoubles() {
    let original: BSONDocument = [
        "price": .double(19.99), "qty": .int32(2), "big": .double(1e15), "nested": .document(["rate": .double(0.5)]),
        "prices": arr(.double(19.99), .double(5)),
    ]
    let edited: BSONDocument = [
        "price": .int32(20), "qty": .double(2.5), "big": .int64(2_000_000_000_000_000),
        "nested": .document(["rate": .int32(1)]), "prices": arr(.int32(20), .double(5)), "new": .int32(3),
    ]
    let restored = IntegerWidths.restoring(edited, like: original)
    #expect(restored["price"] == .double(20))
    #expect(restored["qty"] == .double(2.5))
    #expect(restored["big"] == .double(2e15))
    #expect(restored["nested"] == .document(["rate": .double(1)]))
    #expect(restored["prices"] == arr(.double(20), .double(5)))
    #expect(restored["new"] == .int32(3))
    // An Int64 a Double can't hold exactly keeps the integer it was typed as.
    let exact = IntegerWidths.restoring(["price": .int64(9_007_199_254_740_993)], like: original)
    #expect(exact["price"] == .int64(9_007_199_254_740_993))
}
