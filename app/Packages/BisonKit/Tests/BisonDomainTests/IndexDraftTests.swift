import BSONCore
import BisonDomain
import Foundation
import SuiteTestSupport
import Testing

private typealias Key = IndexDraft.Key

private func draft(_ keys: [(String, IndexDraft.KeyKind)], configure: (inout IndexDraft) -> Void = { _ in })
    -> IndexDraft
{
    var draft = IndexDraft(keys: keys.map { Key(field: $0.0, kind: $0.1) })
    configure(&draft)
    return draft
}

private func messages(_ draft: IndexDraft) -> [String] { draft.validate().map(\.message) }

// MARK: - Output

@Test("keys become a keys document in form order, with each kind's value", .spec("IDX-02"))
func keysDocument() throws {
    let d = draft([
        ("status", .ascending), ("createdAt", .descending), ("body", .text), ("loc", .geo2dsphere), ("uid", .hashed),
    ])
    #expect(
        d.keysDocument == [
            "status": .int32(1), "createdAt": .int32(-1), "body": "text", "loc": "2dsphere", "uid": "hashed",
        ])
    #expect(d.defaultName == "status_1_createdAt_-1_body_text_loc_2dsphere_uid_hashed")
    #expect(
        IndexDraft.KeyKind.allCases.map(\.title) == [
            "Ascending", "Descending", "Text", "2dsphere", "Hashed", "Wildcard",
        ])
}

@Test("wildcard keys index everything, or everything under a path", .spec("IDX-02"))
func wildcardKeys() {
    #expect(Key(field: "", kind: .wildcard).keyName == "$**")
    #expect(Key(field: "$**", kind: .wildcard).keyName == "$**")
    #expect(Key(field: " attrs ", kind: .wildcard).keyName == "attrs.$**")
    #expect(Key(field: "attrs.$**", kind: .wildcard).keyName == "attrs.$**")
    #expect(draft([("attrs", .wildcard)]).keysDocument == ["attrs.$**": .int32(1)])
    #expect(draft([("", .wildcard)]).isValid)
}

@Test("options: only what's set, typed exactly, with pass-through extras", .spec("IDX-02"))
func optionsDocument() throws {
    #expect(try draft([("a", .ascending)]).optionsDocument().isEmpty)
    let d = draft([("createdAt", .ascending)]) {
        $0.name = " by_created "
        $0.isUnique = true
        $0.isHidden = true
        $0.expireAfterSeconds = 3_600
        $0.partialFilterText = "{ status: 'paid', total: { $gt: NumberLong('9007199254740993') } }"
        $0.collationText = "{ locale: 'en', strength: 2 }"
        $0.additionalOptions = ["storageEngine": ["wiredTiger": [:]], "name": "ignored"]
    }
    let options = try d.optionsDocument()
    #expect(
        options.keys == [
            "name", "unique", "hidden", "expireAfterSeconds", "partialFilterExpression", "collation", "storageEngine",
        ])
    #expect(options["name"] == "by_created")
    #expect(options["expireAfterSeconds"] == .int32(3_600))
    #expect(options[path: "partialFilterExpression.total.$gt"] == .int64(9_007_199_254_740_993))
    #expect(options[path: "collation.strength"] == .int32(2))

    var big = d
    big.expireAfterSeconds = Int64(Int32.max) + 1
    #expect(try big.optionsDocument()["expireAfterSeconds"] == .int64(Int64(Int32.max) + 1))

    var sparse = draft([("a", .ascending)])
    sparse.isSparse = true
    #expect(try sparse.optionsDocument() == ["sparse": true])

    let built = try draft([("a", .descending)]) { $0.name = "x" }.build()
    #expect(built.keys == ["a": .int32(-1)] && built.options == ["name": "x"])
}

// MARK: - Validation

@Test("keys: at least one, named, valid paths, no duplicates", .spec("IDX-02"))
func keyValidation() {
    #expect(messages(IndexDraft(keys: [])) == ["Add at least one key."])
    #expect(IndexDraft().validate() == [IndexDraftIssue(.key(0), "Enter a field name.")])
    #expect(!IndexDraft().isValid)
    for bad in ["$a", "a..b", ".a", "a.", "a.$b", "a\0b"] {
        #expect(draft([(bad, .ascending)]).validate().first?.field == .key(0), "\(bad)")
    }
    #expect(draft([("a.$**", .ascending)]).validate().first?.field == .key(0))
    #expect(draft([("$x", .wildcard)]).validate().first?.field == .key(0))
    #expect(draft([("a.b.0", .ascending), ("_id", .descending)]).isValid)
    #expect(
        draft([("a", .ascending), ("b", .ascending), (" a", .descending)]).validate()
            == [IndexDraftIssue(.key(2), "“a” is already a key.")])
}

@Test("kind rules: one hashed, one wildcard, text and wildcard don't mix with special kinds", .spec("IDX-02"))
func kindValidation() {
    #expect(messages(draft([("a", .hashed), ("b", .hashed)])) == ["An index can have only one hashed key."])
    #expect(messages(draft([("", .wildcard), ("b", .wildcard)])) == ["An index can have only one wildcard key."])
    #expect(
        messages(draft([("a", .text), ("b", .geo2dsphere)]))
            == ["A text index can't also have 2dsphere, hashed or wildcard keys."])
    #expect(
        messages(draft([("a", .wildcard), ("b", .hashed)])) == [
            "A wildcard index can't also have 2dsphere or hashed keys."
        ])
    // Allowed: compound text with ordered prefix, compound hashed (4.4+), compound wildcard (7.0+), text on two fields.
    #expect(draft([("a", .ascending), ("b", .text), ("c", .text)]).isValid)
    #expect(draft([("a", .ascending), ("b", .hashed)]).isValid)
    #expect(draft([("a", .ascending), ("", .wildcard)]).isValid)
}

@Test("unique can't be hashed or wildcard", .spec("IDX-02"))
func uniqueValidation() {
    let hashed = draft([("a", .hashed)]) { $0.isUnique = true }
    #expect(hashed.validate() == [IndexDraftIssue(.unique, "Hashed indexes can't be unique.")])
    let wildcard = draft([("", .wildcard)]) { $0.isUnique = true }
    #expect(wildcard.validate() == [IndexDraftIssue(.unique, "Wildcard indexes can't be unique.")])
    #expect(draft([("a", .ascending)]) { $0.isUnique = true }.isValid)
}

@Test("TTL only on a single ordered field other than _id, within range", .spec("IDX-02"))
func ttlValidation() {
    #expect(draft([("createdAt", .ascending)]) { $0.expireAfterSeconds = 0 }.isValid)
    let single = "TTL needs a single-field ascending or descending index on a date field."
    #expect(messages(draft([("a", .ascending), ("b", .ascending)]) { $0.expireAfterSeconds = 60 }) == [single])
    #expect(messages(draft([("a", .hashed)]) { $0.expireAfterSeconds = 60 }) == [single])
    #expect(
        messages(draft([("_id", .ascending)]) { $0.expireAfterSeconds = 60 }) == ["The _id field can't have a TTL."])
    let range = "TTL must be between 0 and 2,147,483,647 seconds."
    #expect(messages(draft([("a", .ascending)]) { $0.expireAfterSeconds = -1 }) == [range])
    #expect(messages(draft([("a", .ascending)]) { $0.expireAfterSeconds = IndexDraft.maxTTLSeconds + 1 }) == [range])
}

@Test("name, sparse + partial, partial filter and collation text", .spec("IDX-02"))
func optionValidation() throws {
    #expect(draft([("a", .ascending)]) { $0.name = "*" }.validate().map(\.field) == [.name])
    #expect(
        draft([("a", .ascending)]) {
            $0.isSparse = true
            $0.partialFilterText = "{ a: { $exists: true } }"
        }.validate().map(\.field) == [.sparse])
    #expect(draft([("a", .ascending)]) { $0.partialFilterText = "  \n" }.isValid)

    let badFilter = draft([("a", .ascending)]) { $0.partialFilterText = "{ a: " }
    let filterIssue = try #require(badFilter.validate().first)
    #expect(filterIssue.field == .partialFilter && filterIssue.message.hasPrefix("Partial filter: "))
    #expect(throws: IndexDraftError.self) { try badFilter.optionsDocument() }
    #expect(throws: IndexDraftError.self) { try badFilter.build() }

    let badCollation = draft([("a", .ascending)]) { $0.collationText = "{ locale: " }
    #expect(badCollation.validate().first?.message.hasPrefix("Collation: ") == true)
    #expect(
        messages(draft([("a", .ascending)]) { $0.collationText = "{ strength: 2 }" })
            == ["Collation needs a locale, for example { locale: \"en\" }."])
    #expect(
        messages(draft([("a", .text)]) { $0.collationText = "{ locale: 'fr' }" })
            == ["Text indexes don't support collation."])
    #expect(draft([("a", .ascending)]) { $0.collationText = "{ locale: 'fr' }" }.isValid)

    let error = IndexDraftError(issues: [IndexDraftIssue(.name, "one"), IndexDraftIssue(.ttl, "two")])
    #expect(error.message == "one\ntwo")
}

// MARK: - JSON tab

@Test("the JSON tab reads { keys, options } and writes it back, both ways", .spec("IDX-02"))
func jsonRoundTrip() throws {
    let text = """
        { keys: { status: 1, createdAt: -1, "attrs.$**": 1 },
          options: { name: "s", unique: false, sparse: true, hidden: true, expireAfterSeconds: 60,
                     collation: { locale: "en" }, weights: { body: 10 } } }
        """
    let d = try IndexDraft(json: text)
    #expect(d.keys.map(\.field) == ["status", "createdAt", "attrs"])
    #expect(d.keys.map(\.kind) == [.ascending, .descending, .wildcard])
    #expect(d.name == "s" && !d.isUnique && d.isSparse && d.isHidden && d.expireAfterSeconds == 60)
    #expect(d.collationText == #"{ locale: "en" }"#)
    #expect(d.additionalOptions == ["weights": ["body": 10]])

    let again = try IndexDraft(json: try d.jsonText())
    #expect(again.keysDocument == d.keysDocument)
    #expect(try again.optionsDocument() == d.optionsDocument())

    #expect(try IndexDraft(keys: [Key(field: "a")]).jsonText() == "{\n  keys: {\n    a: 1\n  }\n}")
    // QA F-M9-2: a key row with no field yet isn't a key.
    #expect(try IndexDraft(keys: [Key(field: "")]).jsonText() == "{\n  keys: {}\n}")
    #expect(try IndexDraft(keys: [Key(field: "a"), Key(field: "")]).jsonText() == "{\n  keys: {\n    a: 1\n  }\n}")
}

@Test("the JSON tab also takes a bare keys document or a listIndexes entry", .spec("IDX-02"))
func jsonShapes() throws {
    let bare = try IndexDraft(
        json: #"{ body: "text", loc: "2dsphere", uid: "hashed", n: 1.0, m: NumberLong(-1), "$**": 1 }"#)
    #expect(bare.keys.map(\.kind) == [.text, .geo2dsphere, .hashed, .ascending, .descending, .wildcard])
    #expect(bare.keys.last?.field == "")

    let entry = try IndexDraft(
        json: #"{ v: 2, key: { a: 1 }, name: "a_1", ns: "x.y", partialFilterExpression: { a: { $gt: 5 } } }"#)
    #expect(entry.name == "a_1" && entry.keysDocument == ["a": .int32(1)])
    #expect(entry.partialFilterText == "{ a: { $gt: 5 } }")
    #expect(entry.additionalOptions.isEmpty)
}

@Test("the JSON tab explains what it can't read", .spec("IDX-02"))
func jsonErrors() {
    func failure(_ text: String) -> IndexDraftIssue? {
        do {
            _ = try IndexDraft(json: text)
            return nil
        } catch {
            return error.issues.first
        }
    }
    #expect(failure("{ a: ")?.field == .json)
    #expect(failure("{ keys: 1 }")?.message == "“keys” must be a document, like { status: 1 }.")
    #expect(
        failure("{ keys: { a: 1 }, extra: 1 }")?.message == "Unexpected “extra”. Use { keys: { … }, options: { … } }.")
    #expect(failure("{ keys: { a: 1 }, options: 5 }")?.field == .json)
    #expect(failure(#"{ loc: "2d" }"#)?.message.contains("“loc” has an index type") == true)
    #expect(failure("{ a: 0 }") != nil)
    #expect(failure("{ a: true }") != nil)
    #expect(failure(#"{ a: "ascending" }"#) != nil)
    #expect(failure(#"{ keys: { a: 1 }, options: { unique: "yes" } }"#)?.message == "“unique” has the wrong type.")
}

@Test(
    "the TTL field takes whole seconds only: anything else sets no TTL and fails, never another number",
    .spec("IDX-02"),
    arguments: [
        ("86400", 86_400 as Int64?, true), (" 30 ", 30, true), ("0", 0, true), ("", nil, true), ("30d", nil, false),
        ("24h", nil, false), ("-1", nil, false), ("1.5", nil, false), ("1e3", nil, false), ("٣٠", nil, false),
        ("99999999999999999999", nil, false),
    ])
func ttlText(_ text: String, _ seconds: Int64?, _ valid: Bool) {
    var draft = IndexDraft(keys: [IndexDraft.Key(field: "at")])
    draft.expireAfterSecondsText = text
    #expect(draft.expireAfterSeconds == seconds)
    #expect(draft.expireAfterSecondsText == text, "the field shows what was typed")
    #expect(draft.validate().contains { $0.field == .ttl } == !valid)
}

@Test(
    "a TTL from the JSON tab must be a whole number", .spec("IDX-02"),
    arguments: [("3600", true), ("3600.0", true), ("NumberLong(60)", true), ("-0.5", false), ("0.9", false)])
func ttlFromJSON(_ value: String, _ accepted: Bool) {
    let json = "{ key: { at: 1 }, expireAfterSeconds: \(value) }"
    let draft = try? IndexDraft(json: json)
    #expect((draft != nil) == accepted, "\(value)")
}
