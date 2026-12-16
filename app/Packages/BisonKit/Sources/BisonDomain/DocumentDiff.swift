import BSONCore
import Foundation

/// Why an edited document can't be saved as an update of the original (EDT-03).
public enum DocumentDiffError: Error, Sendable, Hashable {
    /// The original has no top-level `_id`, so there is nothing to target with `updateOne({_id})`.
    case missingIdentifier
    /// `_id` was changed or removed. MongoDB never allows modifying `_id`.
    case identifierChanged

    public var message: String {
        switch self {
        case .missingIdentifier:
            String(
                localized: "documentDiff.thisDocumentHasNo",
                defaultValue: "This document has no _id, so it can't be updated in place.")
        case .identifierChanged:
            String(localized: "documentDiff.theIdFieldCant", defaultValue: "The _id field can't be changed.")
        }
    }

    public var recoverySuggestion: String {
        switch self {
        case .missingIdentifier:
            String(localized: "documentDiff.insertItAsA", defaultValue: "Insert it as a new document instead.")
        case .identifierChanged:
            String(
                localized: "documentDiff.restoreTheOriginalId",
                defaultValue: "Restore the original _id, or duplicate the document to save it with a new _id.")
        }
    }
}

/// One row of the diff preview shown before saving (EDT-03). Values are rendered in compact mongosh syntax.
public struct DiffLine: Sendable, Hashable {
    public enum Kind: Sendable, Hashable {
        case added
        case removed
        case changed
        /// Top-level fields were reordered; `oldValue`/`newValue` list the field names in order.
        case reordered
    }

    /// Dotted path (`items.2.qty`), a raw key for keys that can't be written as a path, or "" for the document.
    public var path: String
    public var kind: Kind
    public var oldValue: String?
    public var newValue: String?

    public init(path: String, kind: Kind, oldValue: String?, newValue: String?) {
        self.path = path
        self.kind = kind
        self.oldValue = oldValue
        self.newValue = newValue
    }
}

/// One top-level field written by its exact name: set to `value`, or removed when `value` is nil.
public struct FieldWrite: Sendable, Hashable {
    public let name: String
    public let value: BSONValue?

    public init(name: String, value: BSONValue?) {
        self.name = name
        self.value = value
    }
}

/// The minimal update that turns an original document into its edited version (EDT-03), in one of three forms:
///
/// - **Paths** (the usual case): `$set`/`$unset` of the changed paths (`set`, `unset`).
/// - **Fields** (`writesFields`): a changed top-level name can't be written as a path (it contains `.`, starts with
///   `$` or is empty), or new fields don't follow MongoDB's order for appended fields. Every changed top-level field
///   is then written whole, by its exact name, with an update pipeline (`updatePipeline`, MongoDB 5.0+). Other
///   fields and every position stay as they are.
/// - **Replace** (`requiresReplace`): top-level fields were reordered, or the document has duplicate top-level
///   names. Only replacing the whole document reproduces the edit.
public struct DocumentUpdate: Sendable {
    /// Why an edit has to replace the whole document.
    public enum ReplaceReason: Sendable, Hashable {
        /// Top-level fields were reordered (or added out of order alongside a reorder).
        case fieldOrder
        /// The original or edited document has two top-level fields with the same name, which no update can address.
        case duplicateFields
    }

    /// Paths to set, in document order. A path is either a changed leaf or the nearest ancestor that had to be
    /// set whole (reordered keys, arrays of a different length, keys that can't be written as a path). Empty when the
    /// update writes fields.
    public let set: [(path: String, value: BSONValue)]
    /// Paths that exist in the original and not in the edited document. Empty when the update writes fields.
    public let unset: [String]
    /// Top-level fields written by name, in the edited document's order (removals last). The update when
    /// `writesFields`; for a replace, the top-level fields that differ, which guard it when the whole document can't.
    public let fields: [FieldWrite]
    /// The edit can't be expressed by an update; only replacing the whole document reproduces it (`replaceReason`).
    public let requiresReplace: Bool
    /// Why `requiresReplace`; nil otherwise.
    public let replaceReason: ReplaceReason?
    /// Human-readable change list for the diff preview.
    public let changes: [DiffLine]

    /// Builds an update directly, e.g. to re-apply or invert a saved one. Normally produced by
    /// `DocumentDiff.update(from:to:)`.
    public init(
        set: [(path: String, value: BSONValue)], unset: [String], requiresReplace: Bool = false,
        changes: [DiffLine] = [], fields: [FieldWrite] = [], replaceReason: ReplaceReason? = nil
    ) {
        self.set = set
        self.unset = unset
        self.fields = fields
        self.requiresReplace = requiresReplace
        self.replaceReason = requiresReplace ? (replaceReason ?? .fieldOrder) : nil
        self.changes = changes
    }

    /// Whether the update writes whole top-level fields by name (`updatePipeline`) rather than paths.
    public var writesFields: Bool { !requiresReplace && !fields.isEmpty }

    /// `{ $set: {…}, $unset: {…} }` with only the non-empty parts (`$unset` values are `""`).
    public var updateDocument: BSONDocument {
        var parts: [(String, BSONValue)] = []
        if !set.isEmpty { parts.append(("$set", .document(Self.document(set)))) }
        if !unset.isEmpty { parts.append(("$unset", .document(Self.document(unset.map { ($0, "") })))) }
        return Self.document(parts)
    }

    /// The update pipeline for `fields`: one `$mergeObjects` stage sets every written field (an existing field keeps
    /// its position, new ones are appended in order), then an `$unset` stage removes the removed fields a path can
    /// name, and one `$unsetField` stage each removes the others. Names and values sit inside `$literal`, so `.`, `$`
    /// and "$field" strings are data, never paths or expressions; field names are matched by their bytes, whatever the
    /// collation. Only names a path can't address need MongoDB 5.0 (`$unsetField`, and `$getField` in the guard);
    /// the rest runs on 4.2 (QA review D1).
    public var updatePipeline: [BSONDocument] {
        var stages: [BSONDocument] = []
        let sets = fields.compactMap { write in write.value.map { (write.name, $0) } }
        if !sets.isEmpty {
            let merged: BSONValue = [
                "$mergeObjects": .array(BSONDocument(array: ["$$ROOT", ["$literal": .document(Self.document(sets))]]))
            ]
            stages.append(["$replaceWith": merged])
        }
        let removed = fields.filter { $0.value == nil }.map(\.name)
        let named = removed.filter(DocumentDiff.isExpressible)
        if !named.isEmpty {
            stages.append(["$unset": .array(BSONDocument(array: named.map { .string($0) }))])
        }
        for name in removed where !DocumentDiff.isExpressible(name) {
            stages.append([
                "$replaceWith": ["$unsetField": ["field": ["$literal": .string(name)], "input": "$$ROOT"]]
            ])
        }
        return stages
    }

    /// Whether the field pipeline uses operators from MongoDB 5.0 (for names a path can't address).
    public var needsFieldOperators: Bool { fields.contains { !DocumentDiff.isExpressible($0.name) } }

    /// The optional concurrency guard (EDT-03), so saving can't overwrite a change made since the document was loaded.
    ///
    /// An update writes only the changed paths, so it's guarded by `{ _id, <changed path>: <original value>, … }`,
    /// with `{ $exists: false }` for paths that didn't exist originally. Documents and regexes are wrapped in `$eq` so
    /// they compare as values (a bare regex would pattern-match and a sub-document starting with a `$` key would read
    /// as operators); `undefined` and `null` match by type, since the server refuses to compare with `undefined` and
    /// `{ path: null }` also matches a field someone removed.
    ///
    /// Fields written by name are guarded like paths when a path can name them, and by name through `$getField` in
    /// `$expr` otherwise. A field write writes whole top-level fields, so `write`'s callers always guard it: without
    /// the guard, someone else's change inside one of those fields would be reverted.
    ///
    /// A replace writes every field, so it's guarded by the whole original document: a concurrent change to any field
    /// would otherwise be reverted. `$literal` keeps `$`-prefixed keys and "$field" strings in the document literal.
    /// Pass `wholeDocument: false` when that doesn't fit (`canGuardWholeDocument`); the replace is then guarded like an
    /// update, by its changed fields.
    ///
    /// Numeric equality in MongoDB ignores the numeric type, so neither guard detects an int32 ↔ double change of
    /// the same number.
    public func conflictGuard(for original: BSONDocument, wholeDocument: Bool = true) -> BSONDocument {
        let id: (String, BSONValue) = ("_id", original["_id"] ?? .null)
        if requiresReplace, wholeDocument {
            let whole: BSONValue = ["$literal": .document(original)]
            return Self.document([id, ("$expr", ["$eq": .array(BSONDocument(array: ["$$ROOT", whole]))])])
        }
        var filter: [(String, BSONValue)] = [id]
        var conditions: [BSONValue] = []
        if writesFields {
            for field in fields {
                if DocumentDiff.isExpressible(field.name) {
                    filter.append(Self.pathCondition(field.name, in: original))
                } else {
                    conditions.append(Self.fieldCondition(field.name, in: original))
                }
            }
        } else {
            for path in set.map(\.path) + unset { filter.append(Self.pathCondition(path, in: original)) }
            // A replace too large for the whole-document guard: names that paths can't address are guarded by name.
            conditions = fields.filter { !DocumentDiff.isExpressible($0.name) }.map {
                Self.fieldCondition($0.name, in: original)
            }
        }
        if let only = conditions.first, conditions.count == 1 {
            filter.append(("$expr", only))
        } else if !conditions.isEmpty {
            filter.append(("$expr", ["$and": .array(BSONDocument(array: conditions))]))
        }
        return Self.document(filter)
    }

    /// A filter condition: `path` still has its value in `original`, or is still missing.
    static func pathCondition(_ path: String, in original: BSONDocument) -> (String, BSONValue) {
        switch DocumentDiff.value(atPath: path, in: original) {
        case .some(let value):
            switch value {
            case .document, .regex: (path, .document(Self.document([("$eq", value)])))
            case .undefined: (path, ["$type": "undefined"])
            case .null: (path, ["$type": "null"])
            default: (path, value)
            }
        case .none:
            (path, .document(Self.document([("$exists", false)])))
        }
    }

    /// `$expr` condition: the top-level field `name` still has its value in `original` (or is still missing). Like the
    /// path guard, `null`, `undefined` and missing compare by type.
    static func fieldCondition(_ name: String, in original: BSONDocument) -> BSONValue {
        let current: BSONValue = ["$getField": ["field": ["$literal": .string(name)], "input": "$$ROOT"]]
        func type(_ name: String) -> BSONValue {
            ["$eq": .array(BSONDocument(array: [["$type": current], .string(name)]))]
        }
        switch original.first(where: { $0.key.utf8.elementsEqual(name.utf8) })?.value {
        case nil: return type("missing")
        case .null?: return type("null")
        case .undefined?: return type("undefined")
        case let value?: return ["$eq": .array(BSONDocument(array: [current, ["$literal": value]]))]
        }
    }

    /// How saving reaches the server: the update, the field pipeline, or a replacement by `edited` (a pipeline
    /// `$replaceWith` when a top-level name starts with `$`, which a replacement document can't carry).
    public func write(replacingWith edited: BSONDocument) -> DocumentWrite {
        if requiresReplace {
            guard edited.keys.contains(where: { $0.hasPrefix("$") }) else { return .replace(edited) }
            return .pipeline([["$replaceWith": ["$literal": .document(edited)]]])
        }
        return writesFields ? .pipeline(updatePipeline) : .update(updateDocument)
    }

    /// The most a replace's original and replacement may weigh together to carry the whole-document guard. One
    /// update statement holds both, and the server refuses one over its 16 MiB document limit.
    public static let wholeDocumentGuardLimit = 15 * 1_048_576

    /// Whether replacing `original` with `replacement` can carry the whole-document guard.
    public static func canGuardWholeDocument(_ original: BSONDocument, replacement: BSONDocument) -> Bool {
        original.byteCount + replacement.byteCount <= wholeDocumentGuardLimit
    }

    /// Keys come from valid documents or are fixed operator names, and values from documents that already encoded, so
    /// this can't fail. If it ever did, the empty result is refused by `WriteDocumentRules` rather than written.
    static func document(_ elements: [(String, BSONValue)]) -> BSONDocument {
        (try? BSONDocument(elements)) ?? BSONDocument()
    }
}

/// A field name compared by its UTF-8 bytes, as MongoDB compares field names. Swift's `String ==` treats canonically
/// equivalent names (a precomposed and a decomposed "Café") as one, which would hide a rename between them: the diff
/// would see no change and the save would write an empty update, which the server applies as an empty replacement.
struct FieldName: Hashable {
    let name: String

    init(_ name: String) { self.name = name }

    static func == (lhs: FieldName, rhs: FieldName) -> Bool { lhs.name.utf8.elementsEqual(rhs.name.utf8) }

    func hash(into hasher: inout Hasher) {
        for byte in name.utf8 { hasher.combine(byte) }
    }
}

/// Computes and applies minimal document updates (EDT-03).
///
/// **Equality.** Two documents are equal when their BSON bytes are equal: same keys in the same order,
/// same types, same exact values (`1` int32 ≠ `1.0` double, Decimal128 `1.0` ≠ `1.00`, `-0.0` ≠ `0.0`).
///
/// **Ordering.** `apply` follows MongoDB 5.0+ semantics: a `$set` of an existing field keeps its position,
/// `$unset` removes it, and new fields are appended after the existing ones in MongoDB's field order
/// (numeric names first in numeric order, then the rest by UTF-8 bytes). `update(from:to:)` recurses into a
/// sub-document only when that rule reproduces the edited key order exactly; otherwise it sets the whole
/// sub-document. At the top level, an edit paths can't express is written field by field by name (`writesFields`)
/// when that keeps the order. So for every update without `requiresReplace`, `apply(update(a, b), to: a) == b`
/// byte for byte. With `requiresReplace`, the result has the same fields and values as `b` except for
/// top-level order and changed top-level keys that can't be written as paths.
public enum DocumentDiff {
    /// The minimal update from `original` to `edited`, or nil when they are byte-identical.
    public static func update(
        from original: BSONDocument, to edited: BSONDocument
    ) throws(DocumentDiffError) -> DocumentUpdate? {
        guard let id = original["_id"] else { throw .missingIdentifier }
        guard edited["_id"] == id else { throw .identifierChanged }
        guard original != edited else { return nil }

        var collector = Collector()
        let expressible = collector.diffDocument(prefix: nil, original: original, edited: edited)
        let originalNames = original.keys.map(FieldName.init)
        let editedNames = edited.keys.map(FieldName.init)
        // Existing fields moved (new ones appended in any order still count as kept in place).
        if !Self.keepsFieldOrder(original: originalNames, edited: editedNames) {
            collector.changes.append(
                DiffLine(
                    path: "", kind: .reordered, oldValue: original.keys.joined(separator: ", "),
                    newValue: edited.keys.joined(separator: ", ")))
        }
        if collector.changes.isEmpty {
            // Duplicate top-level keys: no path can address them, so show the whole document.
            collector.changes.append(
                DiffLine(
                    path: "", kind: .changed, oldValue: render(.document(original)),
                    newValue: render(.document(edited))))
        }
        // The documents differ, so an update that writes nothing must not be sent as one: the server applies an
        // empty update as an empty replacement, which would leave only `_id`.
        let writesNothing = collector.set.isEmpty && collector.unset.isEmpty
        if expressible, !writesNothing {
            return DocumentUpdate(set: collector.set, unset: collector.unset, changes: collector.changes)
        }
        let hasDuplicates =
            Set(originalNames).count != originalNames.count || Set(editedNames).count != editedNames.count
        if !hasDuplicates, let fields = fieldWrites(original: original, edited: edited), !fields.isEmpty {
            return DocumentUpdate(set: [], unset: [], changes: collector.changes, fields: fields)
        }
        return DocumentUpdate(
            set: collector.set, unset: collector.unset, requiresReplace: true, changes: collector.changes,
            fields: hasDuplicates ? [] : differingFields(original: original, edited: edited),
            replaceReason: hasDuplicates ? .duplicateFields : .fieldOrder)
    }

    /// The top-level fields to write by name to turn `original` into `edited`, or nil when that can't reproduce the
    /// edited order: an existing field keeps its position when set, so the surviving fields must stay in their
    /// original order, with the new ones after them (appended in the order written).
    static func fieldWrites(original: BSONDocument, edited: BSONDocument) -> [FieldWrite]? {
        guard keepsFieldOrder(original: original.keys.map(FieldName.init), edited: edited.keys.map(FieldName.init))
        else { return nil }
        return differingFields(original: original, edited: edited)
    }

    /// Whether the fields `edited` keeps from `original` are still in their original order, with every new field
    /// after them.
    static func keepsFieldOrder(original: [FieldName], edited: [FieldName]) -> Bool {
        let editedSet = Set(edited)
        let originalSet = Set(original)
        let kept = original.filter { editedSet.contains($0) }
        let added = edited.filter { !originalSet.contains($0) }
        return kept + added == edited
    }

    /// Every top-level field whose value differs, in the edited order, then the removed ones (by bytes).
    static func differingFields(original: BSONDocument, edited: BSONDocument) -> [FieldWrite] {
        let originalValues = Dictionary(
            original.map { (FieldName($0.key), $0.value) }, uniquingKeysWith: { first, _ in first })
        let editedNames = Set(edited.keys.map(FieldName.init))
        var writes: [FieldWrite] = []
        for element in edited where originalValues[FieldName(element.key)] != element.value {
            writes.append(FieldWrite(name: element.key, value: element.value))
        }
        for element in original where !editedNames.contains(FieldName(element.key)) {
            writes.append(FieldWrite(name: element.key, value: nil))
        }
        return writes
    }

    /// Applies `update`'s `$set` and `$unset` in memory the way MongoDB does: intermediate documents are
    /// created for missing parents, setting an array index past the end pads with `null`, and unsetting an
    /// array element sets it to `null`. Paths MongoDB would reject (through a scalar, or a non-numeric
    /// component on an array) are ignored; `update(from:to:)` never produces them.
    public static func apply(_ update: DocumentUpdate, to document: BSONDocument) -> BSONDocument {
        if update.writesFields { return applying(update.fields, to: document) }
        let operations =
            update.set.map { Operation(components: components($0.path), action: .set($0.value)) }
            + update.unset.map { Operation(components: components($0.self), action: .unset) }
        return applying(operations, to: document, isArray: false)
    }

    /// Applies field writes the way `updatePipeline` does on the server: a set keeps an existing field's position (the
    /// first with that name, by bytes) or appends the field; a removal drops it.
    static func applying(_ fields: [FieldWrite], to document: BSONDocument) -> BSONDocument {
        var elements = document.map { ($0.key, $0.value) }
        for write in fields {
            let index = elements.firstIndex { $0.0.utf8.elementsEqual(write.name.utf8) }
            switch (index, write.value) {
            case (let index?, let value?): elements[index].1 = value
            case (let index?, nil): elements.remove(at: index)
            case (nil, let value?): elements.append((write.name, value))
            case (nil, nil): break
            }
        }
        return DocumentUpdate.document(elements)
    }

    // MARK: - Paths

    /// Whether `key` can appear as one component of a dotted update path.
    public static func isExpressible(_ key: String) -> Bool {
        !key.isEmpty && !key.contains(".") && !key.hasPrefix("$")
    }

    /// MongoDB's order for fields appended by one update (5.0+): numeric names first in numeric order,
    /// then the others by UTF-8 bytes.
    public static func fieldOrder(_ lhs: String, _ rhs: String) -> Bool {
        switch (numericComponent(lhs), numericComponent(rhs)) {
        case (.some(let l), .some(let r)):
            if l.count != r.count { return l.count < r.count }
            if l != r { return l.utf8.lexicographicallyPrecedes(r.utf8) }
            return lhs.utf8.count < rhs.utf8.count
        case (.some, .none): return true
        case (.none, .some): return false
        case (.none, .none): return lhs.utf8.lexicographicallyPrecedes(rhs.utf8)
        }
    }

    /// The digits without leading zeros, when `key` is all ASCII digits.
    static func numericComponent(_ key: String) -> Substring? {
        guard !key.isEmpty, key.utf8.allSatisfy({ $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }) else {
            return nil
        }
        let trimmed = key.drop { $0 == "0" }
        return trimmed.isEmpty ? "0" : trimmed
    }

    static func components(_ path: String) -> [String] {
        path.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
    }

    static func join(_ prefix: String?, _ key: String) -> String {
        prefix.map { "\($0).\(key)" } ?? key
    }

    /// The value at a dotted path, matching each field name by its bytes (`BSONDocument`'s subscript compares names
    /// with `String ==`, which can land on a different, canonically equivalent field).
    static func value(atPath path: String, in document: BSONDocument) -> BSONValue? {
        var current: BSONValue = .document(document)
        for component in components(path) {
            switch current {
            case .document(let doc), .array(let doc):
                guard let next = doc.first(where: { $0.key.utf8.elementsEqual(component.utf8) }) else { return nil }
                current = next.value
            default:
                return nil
            }
        }
        return current
    }

    static func render(_ value: BSONValue) -> String {
        ShellSyntax.render(value, style: .compact)
    }

    // MARK: - Diff

    private struct Collector {
        var set: [(path: String, value: BSONValue)] = []
        var unset: [String] = []
        var changes: [DiffLine] = []

        /// Records the changes of one document level. Returns false when paths inside it can't reproduce
        /// `edited` exactly (key order, duplicate keys or unexpressible keys); the caller then sets the whole
        /// value, except at the root where the changes are kept and `requiresReplace` is reported.
        mutating func diffDocument(prefix: String?, original: BSONDocument, edited: BSONDocument) -> Bool {
            // Names compare by bytes, as in MongoDB: canonically equivalent names are different fields.
            let originalKeys = original.keys.map(FieldName.init)
            let editedKeys = edited.keys.map(FieldName.init)
            guard Set(originalKeys).count == originalKeys.count, Set(editedKeys).count == editedKeys.count else {
                return false
            }
            let originalValues = Dictionary(uniqueKeysWithValues: zip(originalKeys, original.values))
            let editedValues = Dictionary(uniqueKeysWithValues: zip(editedKeys, edited.values))
            var expressible = true

            for (field, new) in zip(editedKeys, edited.values) {
                let key = field.name
                let old = originalValues[field]
                guard old != new else { continue }
                guard DocumentDiff.isExpressible(key) else {
                    expressible = false
                    if prefix == nil {
                        changes.append(line(path: key, old: old, new: new))
                    }
                    continue
                }
                diffValue(path: DocumentDiff.join(prefix, key), original: old, edited: new)
            }
            for field in originalKeys where editedValues[field] == nil {
                let key = field.name
                guard DocumentDiff.isExpressible(key) else {
                    expressible = false
                    if prefix == nil {
                        changes.append(line(path: key, old: originalValues[field], new: nil))
                    }
                    continue
                }
                let path = DocumentDiff.join(prefix, key)
                unset.append(path)
                changes.append(line(path: path, old: originalValues[field], new: nil))
            }

            return expressible && Self.preservesOrder(original: originalKeys, edited: editedKeys)
        }

        /// Whether keeping the surviving keys in place and appending the new ones in MongoDB's field order
        /// yields exactly `edited`.
        static func preservesOrder(original: [FieldName], edited: [FieldName]) -> Bool {
            let editedSet = Set(edited)
            let originalSet = Set(original)
            let kept = original.filter { editedSet.contains($0) }
            let added = edited.filter { !originalSet.contains($0) }.sorted { DocumentDiff.fieldOrder($0.name, $1.name) }
            return kept + added == edited
        }

        mutating func diffValue(path: String, original: BSONValue?, edited: BSONValue) {
            switch (original, edited) {
            case (.document(let old)?, .document(let new)):
                var nested = Collector()
                if nested.diffDocument(prefix: path, original: old, edited: new) {
                    absorb(nested)
                    return
                }
            case (.array(let old)?, .array(let new)):
                let oldValues = old.values
                let newValues = new.values
                if oldValues.count == newValues.count, isCanonicalArray(old), isCanonicalArray(new) {
                    for (index, (o, n)) in zip(oldValues, newValues).enumerated() where o != n {
                        diffValue(path: "\(path).\(index)", original: o, edited: n)
                    }
                    return
                }
            default:
                break
            }
            set.append((path, edited))
            changes.append(line(path: path, old: original, new: edited))
        }

        mutating func absorb(_ other: Collector) {
            set += other.set
            unset += other.unset
            changes += other.changes
        }

        func isCanonicalArray(_ array: BSONDocument) -> Bool {
            array.keys.enumerated().allSatisfy { $0.element == String($0.offset) }
        }

        func line(path: String, old: BSONValue?, new: BSONValue?) -> DiffLine {
            let kind: DiffLine.Kind = old == nil ? .added : new == nil ? .removed : .changed
            return DiffLine(
                path: path, kind: kind, oldValue: old.map(DocumentDiff.render), newValue: new.map(DocumentDiff.render))
        }
    }

    // MARK: - Apply

    private enum Action {
        case set(BSONValue)
        case unset
    }

    private struct Operation {
        var components: [String]
        var action: Action

        var isUnset: Bool {
            if case .unset = action { return true }
            return false
        }

        func droppingFirst() -> Operation {
            Operation(components: Array(components.dropFirst()), action: action)
        }
    }

    private static func applying(_ operations: [Operation], to document: BSONDocument, isArray: Bool) -> BSONDocument {
        // Grouped by the field name's bytes, as MongoDB matches them.
        var groups: [FieldName: [Operation]] = [:]
        for operation in operations {
            groups[FieldName(operation.components[0]), default: []].append(operation)
        }
        var elements: [(String, BSONValue)] = []
        var touched = Set<FieldName>()
        for element in document {
            let field = FieldName(element.key)
            guard let group = groups[field], !touched.contains(field) else {
                elements.append((element.key, element.value))
                continue
            }
            touched.insert(field)
            if let value = resolve(group, existing: element.value) {
                elements.append((element.key, value))
            } else if isArray {
                elements.append((element.key, .null))
            }
        }
        for field in groups.keys.filter({ !touched.contains($0) }).sorted(by: { fieldOrder($0.name, $1.name) }) {
            guard let group = groups[field], let value = resolve(group, existing: nil) else { continue }
            if isArray {
                guard let index = Int(field.name), index >= elements.count else { continue }
                while elements.count < index { elements.append((String(elements.count), .null)) }
            }
            elements.append((field.name, value))
        }
        return isArray ? BSONDocument(array: elements.map(\.1)) : DocumentUpdate.document(elements)
    }

    /// The new value for one field, or nil when it ends up absent.
    private static func resolve(_ operations: [Operation], existing: BSONValue?) -> BSONValue? {
        if let direct = operations.last(where: { $0.components.count == 1 }) {
            switch direct.action {
            case .set(let value): return value
            case .unset: return nil
            }
        }
        let nested = operations.map { $0.droppingFirst() }
        switch existing {
        case .document(let doc)?:
            return .document(applying(nested, to: doc, isArray: false))
        case .array(let doc)?:
            return .array(applying(nested, to: doc, isArray: true))
        case nil:
            let sets = nested.filter { !$0.isUnset }
            return sets.isEmpty ? nil : .document(applying(sets, to: BSONDocument(), isArray: false))
        case let scalar?:
            return scalar
        }
    }
}
