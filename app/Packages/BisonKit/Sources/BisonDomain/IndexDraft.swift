import BSONCore
import Foundation

/// A problem with an index draft, attached to the form field it's about (IDX-02).
public struct IndexDraftIssue: Hashable, Sendable {
    public enum Field: Hashable, Sendable {
        /// The key list as a whole (none, or an invalid combination of kinds).
        case keys
        /// The key at this position.
        case key(Int)
        case name, unique, sparse, ttl, partialFilter, collation
        /// The JSON text as a whole.
        case json
    }

    public var field: Field
    public var message: String

    public init(_ field: Field, _ message: String) {
        self.field = field
        self.message = message
    }
}

/// Why a draft can't become a `createIndexes` request.
public struct IndexDraftError: Error, Hashable, Sendable {
    public var issues: [IndexDraftIssue]

    public init(issues: [IndexDraftIssue]) {
        self.issues = issues
    }

    public init(_ field: IndexDraftIssue.Field, _ message: String) {
        self.init(issues: [IndexDraftIssue(field, message)])
    }

    public var message: String { issues.map(\.message).joined(separator: "\n") }
}

/// The "Create Index" form (IDX-02): key fields with their kinds plus options. Converts both ways to the JSON tab
/// (`{ keys: …, options: … }`) and builds the exact `keys` and `options` documents for `createIndexes`.
public struct IndexDraft: Hashable, Sendable {
    public enum KeyKind: String, CaseIterable, Hashable, Sendable {
        case ascending, descending, text
        case geo2dsphere = "2dsphere"
        case hashed, wildcard

        public var title: String {
            switch self {
            case .ascending: String(localized: "indexDraft.ascending", defaultValue: "Ascending")
            case .descending: String(localized: "indexDraft.descending", defaultValue: "Descending")
            case .text: String(localized: "indexDraft.text", defaultValue: "Text")
            case .geo2dsphere: String(localized: "indexDraft.geo2dsphere", defaultValue: "2dsphere")
            case .hashed: String(localized: "indexDraft.hashed", defaultValue: "Hashed")
            case .wildcard: String(localized: "indexDraft.wildcard", defaultValue: "Wildcard")
            }
        }

        /// The value in the keys document.
        public var value: BSONValue {
            switch self {
            case .ascending, .wildcard: .int32(1)
            case .descending: .int32(-1)
            case .text: "text"
            case .geo2dsphere: "2dsphere"
            case .hashed: "hashed"
            }
        }

        var isOrdered: Bool { self == .ascending || self == .descending }
    }

    public struct Key: Hashable, Sendable, Identifiable {
        public var id: UUID
        /// The field path. For a wildcard key: the path under which every field is indexed, or empty for all fields.
        public var field: String
        public var kind: KeyKind

        public init(id: UUID = UUID(), field: String, kind: KeyKind = .ascending) {
            self.id = id
            self.field = field
            self.kind = kind
        }

        /// The key's name in the keys document: the field, or `path.$**` / `$**` for a wildcard.
        public var keyName: String {
            let path = field.trimmingCharacters(in: .whitespaces)
            guard kind == .wildcard else { return path }
            if path.isEmpty || path == "$**" { return "$**" }
            return path.hasSuffix(".$**") ? path : path + ".$**"
        }
    }

    public var keys: [Key]
    /// Empty = let the server name it (`status_1_createdAt_-1`).
    public var name: String
    public var isUnique: Bool
    public var isSparse: Bool
    public var isHidden: Bool
    /// TTL (seconds after the indexed date); nil = no TTL.
    public var expireAfterSeconds: Int64?
    /// The form's TTL text as typed; nil when the TTL was set otherwise (in code, from the JSON tab).
    public private(set) var typedExpireAfterSeconds: String?

    /// The form's TTL field. Only whole seconds in plain digits set a TTL: anything else ("30d", "1.5", "-1") sets
    /// none and fails validation, so an index never gets another number of seconds than the one typed (a TTL index
    /// deletes documents).
    public var expireAfterSecondsText: String {
        get { typedExpireAfterSeconds ?? expireAfterSeconds.map(String.init) ?? "" }
        set {
            typedExpireAfterSeconds = newValue
            expireAfterSeconds = Self.wholeSeconds(newValue)
        }
    }

    /// Plain digits, as a number of seconds; nil for anything else (or nothing).
    static func wholeSeconds(_ text: String) -> Int64? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return Int64(trimmed)
    }
    /// `partialFilterExpression` in shell syntax; empty = none.
    public var partialFilterText: String
    /// `collation` in shell syntax; empty = none.
    public var collationText: String
    /// Options the form doesn't edit (weights, `default_language`, `wildcardProjection`, …), kept from the JSON tab
    /// and sent unchanged so switching tabs never drops anything.
    public var additionalOptions: BSONDocument

    public init(
        keys: [Key] = [Key(field: "")], name: String = "", isUnique: Bool = false, isSparse: Bool = false,
        isHidden: Bool = false, expireAfterSeconds: Int64? = nil, partialFilterText: String = "",
        collationText: String = "", additionalOptions: BSONDocument = [:]
    ) {
        self.keys = keys
        self.name = name
        self.isUnique = isUnique
        self.isSparse = isSparse
        self.isHidden = isHidden
        self.expireAfterSeconds = expireAfterSeconds
        self.partialFilterText = partialFilterText
        self.collationText = collationText
        self.additionalOptions = additionalOptions
    }

    public static let maxTTLSeconds = Int64(Int32.max)

    // MARK: - Output

    /// The keys document, in form order.
    public var keysDocument: BSONDocument {
        (try? BSONDocument(keys.map { ($0.keyName, $0.kind.value) })) ?? BSONDocument()
    }

    /// The name the server generates when none is given, e.g. `status_1_createdAt_-1` (a placeholder for the form).
    public var defaultName: String {
        keys.map { key in
            let value =
                switch key.kind.value {
                case .int32(let n): String(n)
                case .string(let s): s
                default: ""
                }
            return "\(key.keyName)_\(value)"
        }.joined(separator: "_")
    }

    /// The options document. Throws only when the partial filter or collation text doesn't parse.
    public func optionsDocument() throws(IndexDraftError) -> BSONDocument {
        var fields: [(String, BSONValue)] = []
        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        if !trimmedName.isEmpty { fields.append(("name", .string(trimmedName))) }
        if isUnique { fields.append(("unique", true)) }
        if isSparse { fields.append(("sparse", true)) }
        if isHidden { fields.append(("hidden", true)) }
        if let ttl = expireAfterSeconds {
            fields.append(("expireAfterSeconds", Int32(exactly: ttl).map(BSONValue.int32) ?? .int64(ttl)))
        }
        if let filter = try parsed(partialFilterText, field: .partialFilter) {
            fields.append(("partialFilterExpression", .document(filter)))
        }
        if let collation = try parsed(collationText, field: .collation) {
            fields.append(("collation", .document(collation)))
        }
        let known = Set(fields.map(\.0))
        fields += additionalOptions.filter { !known.contains($0.key) }.map { ($0.key, $0.value) }
        return (try? BSONDocument(fields)) ?? BSONDocument()
    }

    /// Validates, then returns the `createIndexes` keys and options.
    public func build() throws(IndexDraftError) -> (keys: BSONDocument, options: BSONDocument) {
        let issues = validate()
        guard issues.isEmpty else { throw IndexDraftError(issues: issues) }
        return (keysDocument, try optionsDocument())
    }

    // MARK: - Validation

    public var isValid: Bool { validate().isEmpty }

    /// Every problem with the draft, in form order. Mirrors the server's rules so the form can say what's wrong
    /// before anything is sent.
    public func validate() -> [IndexDraftIssue] {
        var issues: [IndexDraftIssue] = []
        if keys.isEmpty {
            issues.append(
                IndexDraftIssue(
                    .keys, String(localized: "indexDraft.addAtLeastOne", defaultValue: "Add at least one key.")))
        }
        var seen: Set<String> = []
        for (index, key) in keys.enumerated() {
            let path = key.field.trimmingCharacters(in: .whitespaces)
            if path.isEmpty && key.kind != .wildcard {
                issues.append(
                    IndexDraftIssue(
                        .key(index),
                        String(localized: "indexDraft.enterAFieldName", defaultValue: "Enter a field name.")))
            } else if !Self.isValidPath(key.keyName, wildcard: key.kind == .wildcard) {
                issues.append(
                    IndexDraftIssue(
                        .key(index),
                        String(
                            localized: "indexDraft.isntAValidField", defaultValue: "“\(path)” isn't a valid field path."
                        )))
            } else if !seen.insert(key.keyName).inserted {
                issues.append(
                    IndexDraftIssue(
                        .key(index),
                        String(
                            localized: "indexDraft.isAlreadyAKey", defaultValue: "“\(key.keyName)” is already a key.")))
            }
        }
        issues += kindIssues()
        issues += optionIssues()
        return issues
    }

    private func count(_ kind: KeyKind) -> Int { keys.count { $0.kind == kind } }

    private func kindIssues() -> [IndexDraftIssue] {
        var issues: [IndexDraftIssue] = []
        let text = count(.text)
        let hashed = count(.hashed)
        let wildcard = count(.wildcard)
        let geo = count(.geo2dsphere)
        if hashed > 1 {
            issues.append(
                IndexDraftIssue(
                    .keys,
                    String(
                        localized: "indexDraft.anIndexCanHave", defaultValue: "An index can have only one hashed key."))
            )
        }
        if wildcard > 1 {
            issues.append(
                IndexDraftIssue(
                    .keys,
                    String(
                        localized: "indexDraft.anIndexCanHaveOnly",
                        defaultValue: "An index can have only one wildcard key.")))
        }
        if text > 0, hashed + wildcard + geo > 0 {
            issues.append(
                IndexDraftIssue(
                    .keys,
                    String(
                        localized: "indexDraft.aTextIndexCant",
                        defaultValue: "A text index can't also have 2dsphere, hashed or wildcard keys.")))
        } else if wildcard > 0, hashed + geo > 0 {
            issues.append(
                IndexDraftIssue(
                    .keys,
                    String(
                        localized: "indexDraft.aWildcardIndexCant",
                        defaultValue: "A wildcard index can't also have 2dsphere or hashed keys.")))
        }
        if isUnique, hashed > 0 {
            issues.append(
                IndexDraftIssue(
                    .unique,
                    String(localized: "indexDraft.hashedIndexesCantBe", defaultValue: "Hashed indexes can't be unique.")
                ))
        }
        if isUnique, wildcard > 0 {
            issues.append(
                IndexDraftIssue(
                    .unique,
                    String(
                        localized: "indexDraft.wildcardIndexesCantBe", defaultValue: "Wildcard indexes can't be unique."
                    )))
        }
        return issues
    }

    private func optionIssues() -> [IndexDraftIssue] {
        var issues: [IndexDraftIssue] = []
        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        if trimmedName == "*" || trimmedName.contains("\0") {
            issues.append(
                IndexDraftIssue(
                    .name,
                    String(
                        localized: "indexDraft.cantBeUsedAs",
                        defaultValue: "“\(trimmedName)” can't be used as an index name.")))
        }
        if let typed = typedExpireAfterSeconds, !typed.trimmingCharacters(in: .whitespaces).isEmpty,
            Self.wholeSeconds(typed) == nil
        {
            issues.append(
                IndexDraftIssue(
                    .ttl,
                    String(
                        localized: "indexDraft.ttlWholeSeconds",
                        defaultValue: "Type the TTL in whole seconds, such as 86400 for a day.")))
        }
        if let ttl = expireAfterSeconds {
            if !(0...Self.maxTTLSeconds).contains(ttl) {
                issues.append(
                    IndexDraftIssue(
                        .ttl,
                        String(
                            localized: "indexDraft.ttlMustBeBetween",
                            defaultValue: "TTL must be between 0 and 2,147,483,647 seconds.")))
            }
            if keys.count != 1 || !keys[0].kind.isOrdered {
                issues.append(
                    IndexDraftIssue(
                        .ttl,
                        String(
                            localized: "indexDraft.ttlNeedsASingle",
                            defaultValue: "TTL needs a single-field ascending or descending index on a date field.")))
            } else if keys[0].keyName == "_id" {
                issues.append(
                    IndexDraftIssue(
                        .ttl,
                        String(localized: "indexDraft.theIdFieldCant", defaultValue: "The _id field can't have a TTL."))
                )
            }
        }
        let hasPartialFilter = !partialFilterText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if isSparse, hasPartialFilter {
            issues.append(
                IndexDraftIssue(
                    .sparse,
                    String(
                        localized:
                            "indexDraft.anIndexCantBe",
                        defaultValue:
                            "An index can't be both sparse and partial. The partial filter already skips documents.")))
        }
        do {
            _ = try parsed(partialFilterText, field: .partialFilter)
            if let collation = try parsed(collationText, field: .collation) {
                if case .string(let locale) = collation["locale"], !locale.isEmpty {
                    if count(.text) > 0 {
                        issues.append(
                            IndexDraftIssue(
                                .collation,
                                String(
                                    localized: "indexDraft.textIndexesDontSupport",
                                    defaultValue: "Text indexes don't support collation.")))
                    }
                } else {
                    issues.append(
                        IndexDraftIssue(
                            .collation,
                            String(
                                localized: "indexDraft.collationNeedsALocale",
                                defaultValue: "Collation needs a locale, for example { locale: \"en\" }.")))
                }
            }
        } catch {
            issues += error.issues
        }
        return issues
    }

    /// A field path: non-empty components that don't start with `$`, except a wildcard's own trailing `$**`.
    static func isValidPath(_ keyName: String, wildcard: Bool) -> Bool {
        if keyName.contains("\0") { return false }
        var path = keyName
        if wildcard {
            if path == "$**" { return true }
            path = String(path.dropLast(4))  // ".$**"
        }
        let components = path.split(separator: ".", omittingEmptySubsequences: false)
        return components.allSatisfy { !$0.isEmpty && !$0.hasPrefix("$") }
    }

    /// Shell text parsed as a document; nil when blank.
    private func parsed(_ text: String, field: IndexDraftIssue.Field) throws(IndexDraftError) -> BSONDocument? {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        do {
            return try ShellParser().parseDocument(text)
        } catch {
            let label =
                field == .collation
                ? String(localized: "common.collation", defaultValue: "Collation")
                : String(localized: "indexDraft.partialFilter", defaultValue: "Partial filter")
            throw IndexDraftError(field, "\(label): \(error.message)")
        }
    }

    // MARK: - JSON tab

    /// `{ keys: {…}, options: {…} }` in shell syntax (options left out when there are none).
    public func jsonText() throws(IndexDraftError) -> String {
        let options = try optionsDocument()
        // A key row with no field yet isn't a key (QA F-M9-2: the untouched form became `{ "": 1 }`).
        let keys = (try? BSONDocument(keys.filter { !$0.keyName.isEmpty }.map { ($0.keyName, $0.kind.value) }))
        var fields: [(String, BSONValue)] = [("keys", .document(keys ?? BSONDocument()))]
        if !options.isEmpty { fields.append(("options", .document(options))) }
        return ShellSyntax.render((try? BSONDocument(fields)) ?? BSONDocument())
    }

    /// Reads the JSON tab: `{ keys: {…}, options: {…} }`, a `listIndexes` entry (`{ key: {…}, name: …, … }`), or
    /// just a keys document (`{ status: 1, createdAt: -1 }`).
    public init(json text: String) throws(IndexDraftError) {
        let document: BSONDocument
        do {
            document = try ShellParser().parseDocument(text)
        } catch {
            throw IndexDraftError(.json, error.message)
        }
        let keys: BSONDocument
        var options: [(String, BSONValue)] = []
        if case .document(let entryKeys)? = document["key"] {
            keys = entryKeys
            options = document.filter { !["key", "v", "ns"].contains($0.key) }.map { ($0.key, $0.value) }
        } else if let keysValue = document["keys"] {
            guard case .document(let given) = keysValue else {
                throw IndexDraftError(
                    .json,
                    String(
                        localized: "indexDraft.keysMustBeA",
                        defaultValue: "“keys” must be a document, like { status: 1 }."))
            }
            keys = given
            for element in document where element.key != "keys" {
                guard element.key == "options", case .document(let given) = element.value else {
                    throw IndexDraftError(
                        .json,
                        String(
                            localized: "indexDraft.unexpectedUseKeysOptions",
                            defaultValue: "Unexpected “\(element.key)”. Use { keys: { … }, options: { … } }."))
                }
                options = given.map { ($0.key, $0.value) }
            }
        } else {
            keys = document
        }
        self.init(keys: try keys.map { element throws(IndexDraftError) in try Self.key(element) })
        try apply(options)
    }

    private static func key(_ element: BSONDocument.Element) throws(IndexDraftError) -> Key {
        let name = element.key
        let unsupported = IndexDraftError(
            .json,
            String(
                localized:
                    "indexDraft.hasAnIndexType",
                defaultValue:
                    "“\(name)” has an index type Tallhorn can't edit. Use 1, -1, \"text\", \"2dsphere\" or \"hashed\".")
        )
        switch element.value {
        case .int32, .int64, .double:
            let sign = ExplainSummarizer.integer(element.value).map { $0.signum() } ?? 0
            if name == "$**" || name.hasSuffix(".$**") {
                return Key(field: name == "$**" ? "" : String(name.dropLast(4)), kind: .wildcard)
            }
            guard sign != 0 else { throw unsupported }
            return Key(field: name, kind: sign > 0 ? .ascending : .descending)
        case .string(let type):
            guard let kind = KeyKind(rawValue: type), [.text, .geo2dsphere, .hashed].contains(kind) else {
                throw unsupported
            }
            return Key(field: name, kind: kind)
        default:
            throw unsupported
        }
    }

    /// A TTL from the JSON tab: a whole number only, so `1.5` or `-0.5` is refused rather than becoming another
    /// number of seconds.
    static func wholeSeconds(_ value: BSONValue) -> Int64? {
        switch value {
        case .int32(let number): Int64(number)
        case .int64(let number): number
        case .double(let number): number.rounded(.towardZero) == number ? Int64(exactly: number) : nil
        default: nil
        }
    }

    private mutating func apply(_ options: [(String, BSONValue)]) throws(IndexDraftError) {
        var extra: [(String, BSONValue)] = []
        for (key, value) in options {
            switch (key, value) {
            case ("name", .string(let given)): name = given
            case ("unique", .bool(let flag)): isUnique = flag
            case ("sparse", .bool(let flag)): isSparse = flag
            case ("hidden", .bool(let flag)): isHidden = flag
            case ("expireAfterSeconds", _) where Self.wholeSeconds(value) != nil:
                expireAfterSeconds = Self.wholeSeconds(value)
                typedExpireAfterSeconds = nil
            case ("partialFilterExpression", .document(let filter)):
                partialFilterText = ShellSyntax.render(.document(filter))
            case ("collation", .document(let collation)):
                collationText = ShellSyntax.render(.document(collation))
            case ("name", _), ("unique", _), ("sparse", _), ("hidden", _), ("expireAfterSeconds", _),
                ("partialFilterExpression", _), ("collation", _):
                throw IndexDraftError(
                    .json, String(localized: "indexDraft.hasTheWrongType", defaultValue: "“\(key)” has the wrong type.")
                )
            default:
                extra.append((key, value))
            }
        }
        additionalOptions = (try? BSONDocument(extra)) ?? BSONDocument()
    }
}
