import BSONCore
import Foundation

/// The document editor's tree model (EDT-01): a value type with stable node ids, so the tree view can keep
/// selection and expansion across edits.
///
/// Untouched values stay byte-exact: a container that has no edited descendant is emitted from its original
/// bytes, and scalars are never re-encoded through another type. Values that fail validation keep their
/// last valid value and are reported in `issues`, so `document` is always encodable. Raw EJSON switching
/// (EDT-02) happens in the feature layer: it turns the text into a `BSONDocument` and builds a new tree.
public struct EditableDocument: Sendable, Hashable {
    public struct NodeID: Sendable, Hashable, Comparable {
        let raw: Int

        public static func < (lhs: NodeID, rhs: NodeID) -> Bool { lhs.raw < rhs.raw }
    }

    public struct Node: Sendable, Hashable, Identifiable {
        public let id: NodeID
        public internal(set) var parent: NodeID?
        /// The field name. Array elements have their index as key; `displayKey(of:)` keeps it current.
        public internal(set) var key: String
        /// The current value for scalars; for containers the value as of the last whole replacement.
        public internal(set) var value: BSONValue
        public internal(set) var type: BSONEditType
        /// Child rows of an object or array, in order.
        public internal(set) var children: [NodeID]
        /// Text the user typed that isn't applied yet (or didn't validate); the node keeps its last valid `value`
        /// meanwhile.
        public internal(set) var pendingText: String?
        /// Why applying `pendingText` failed.
        public internal(set) var textError: EditError?
        /// A field name the user typed that isn't applied yet (or couldn't be).
        public internal(set) var pendingKey: String?
        /// Why applying `pendingKey` failed.
        public internal(set) var keyError: EditError?
        /// A descendant changed, so the container's original bytes can't be reused.
        var isDirty = false
        /// The field name the node had when the document was loaded; nil for fields added since. An empty name is
        /// valid in MongoDB 5.0+, so one that came with the document isn't flagged, only a name the user cleared.
        public internal(set) var loadedKey: String? = nil
    }

    public private(set) var rootIDs: [NodeID] = []
    private var nodes: [NodeID: Node] = [:]
    private var nextID = 0
    private var isDirty = false
    /// True while `init` builds the nodes of the loaded document (`Node.loadedKey`).
    private var isLoading = false
    private let original: BSONDocument
    /// Whether the top-level `_id` is read-only (updating an existing document). Off for new documents.
    public let lockIdentifier: Bool

    public init(_ document: BSONDocument, lockIdentifier: Bool = true) {
        self.original = document
        self.lockIdentifier = lockIdentifier
        isLoading = true
        rootIDs = document.map { insertNode(key: $0.key, value: $0.value, parent: nil) }
        isLoading = false
    }

    // MARK: - Reading

    /// The edited document. Untouched sub-trees keep their original bytes.
    public var document: BSONDocument {
        guard isDirty else { return original }
        return DocumentUpdate.document(rootIDs.map { (nodes[$0]?.key ?? "", build($0)) })
    }

    public subscript(id: NodeID) -> Node? { nodes[id] }

    /// Children of `parent`, or the top-level fields when `parent` is nil.
    public func children(of parent: NodeID?) -> [NodeID] {
        guard let parent else { return rootIDs }
        return nodes[parent]?.children ?? []
    }

    /// The field name, or the current index for array elements.
    public func displayKey(of id: NodeID) -> String {
        guard let node = nodes[id] else { return "" }
        if let parent = node.parent, nodes[parent]?.type == .array {
            return String(nodes[parent]?.children.firstIndex(of: id) ?? 0)
        }
        return node.key
    }

    /// Keys from the top level down to `id`, e.g. `["items", "2", "qty"]`.
    public func path(of id: NodeID) -> [String] {
        var path: [String] = []
        var current: NodeID? = id
        while let node = current.flatMap({ nodes[$0] }) {
            path.insert(displayKey(of: node.id), at: 0)
            current = node.parent
        }
        return path
    }

    /// What the value field shows: the text being typed (or that didn't validate), or the value's edit text.
    public func editText(of id: NodeID, timeZone: TimeZone = .gmt) -> String {
        guard let node = nodes[id] else { return "" }
        return node.pendingText ?? EditableValue.editText(for: node.value, timeZone: timeZone)
    }

    /// What the field-name field shows: the name being typed (or that couldn't be applied), or the current name.
    public func editKey(of id: NodeID) -> String {
        guard let node = nodes[id] else { return "" }
        return node.pendingKey ?? node.key
    }

    /// Validation problems per node: invalid pending text, field names that couldn't be applied, empty field names
    /// and duplicate field names within one object. Saving should be disabled while this isn't empty.
    public var issues: [NodeID: EditError] {
        var issues: [NodeID: EditError] = [:]
        func checkKeys(_ ids: [NodeID]) {
            var seen: [FieldName: Int] = [:]
            for id in ids { seen[FieldName(nodes[id]?.key ?? ""), default: 0] += 1 }
            for id in ids {
                guard let key = nodes[id]?.key else { continue }
                if key.isEmpty, nodes[id]?.loadedKey != "" {
                    issues[id] = .emptyKey
                } else if seen[FieldName(key), default: 0] > 1 {
                    issues[id] = .duplicateKey(key)
                }
            }
        }
        checkKeys(rootIDs)
        for node in nodes.values {
            if node.type == .object { checkKeys(node.children) }
            if let error = node.keyError { issues[node.id] = error }
            if let error = node.textError { issues[node.id] = error }
        }
        return issues
    }

    /// The problem with one field, as in `issues`, without checking the whole document (each row of a large
    /// document asks for its own).
    public func issue(for id: NodeID) -> EditError? {
        guard let node = nodes[id] else { return nil }
        if let error = node.textError ?? node.keyError { return error }
        guard node.parent.flatMap({ nodes[$0]?.type }) != .array else { return nil }
        if node.key.isEmpty, node.loadedKey != "" { return .emptyKey }
        let name = FieldName(node.key)
        let duplicates = children(of: node.parent).filter { nodes[$0].map { FieldName($0.key) == name } ?? false }
        return duplicates.count > 1 ? .duplicateKey(node.key) : nil
    }

    public var isValid: Bool { issues.isEmpty }

    /// Whether a typed value or field name differs from what the field holds: not applied yet, or invalid.
    public func hasPendingEdits(timeZone: TimeZone = .gmt) -> Bool {
        nodes.values.contains { node in
            if let key = node.pendingKey, !key.utf8.elementsEqual(node.key.utf8) { return true }
            guard let text = node.pendingText else { return false }
            return !text.utf8.elementsEqual(EditableValue.editText(for: node.value, timeZone: timeZone).utf8)
        }
    }

    // MARK: - Editing values

    /// Parses `text` as the node's current type. On failure the text and error are kept on the node (shown
    /// inline) and the error is thrown; the node's value is unchanged.
    public mutating func setText(_ text: String, for id: NodeID, timeZone: TimeZone = .gmt) throws(EditError) {
        try setPendingText(text, for: id)
        try commitText(for: id, timeZone: timeZone)
    }

    /// Keeps `text` as the value being typed, without parsing it, so the field shows exactly what was typed:
    /// reformatting on every keystroke would turn "2" into "2.0" while typing 20. `commitText(for:timeZone:)`
    /// applies it (Return, leaving the field, before saving). Typing clears an earlier error until then.
    public mutating func setPendingText(_ text: String, for id: NodeID) throws(EditError) {
        let node = try editableNode(id)
        guard node.type.isTextEditable else { throw .readOnly(node.type) }
        // A text field sends its text again when editing ends: that isn't typing, and must not hide the error.
        guard !Self.same(node.pendingText, text) else { return }
        nodes[id]?.pendingText = text
        nodes[id]?.textError = nil
    }

    /// Parses the text being typed as the node's type and stores the value. Text that doesn't validate stays, with
    /// its error, and the error is thrown; the node keeps its last valid value.
    public mutating func commitText(for id: NodeID, timeZone: TimeZone = .gmt) throws(EditError) {
        let node = try editableNode(id)
        guard let text = node.pendingText else { return }
        let subtype: UInt8 = if case .binary(let binary) = node.value { binary.subtype } else { BSONBinary.generic }
        switch EditableValue.parse(text, as: node.type, timeZone: timeZone, binarySubtype: subtype) {
        case .success(let value) where value == node.value:
            // The same value (e.g. retyped): the document stays byte-exact.
            nodes[id]?.pendingText = nil
            nodes[id]?.textError = nil
        case .success(let value):
            replaceValue(of: id, with: value)
        case .failure(let error):
            nodes[id]?.textError = error
            throw error
        }
    }

    /// Keeps `key` as the field name being typed; `commitKey(for:)` applies it (Return, leaving the field, before
    /// saving).
    public mutating func setPendingKey(_ key: String, for id: NodeID) throws(EditError) {
        let node = try editableNode(id)
        guard parentType(of: node) != .array else { throw .invalidOperation }
        guard !Self.same(node.pendingKey, key) else { return }
        nodes[id]?.pendingKey = key
        nodes[id]?.keyError = nil
    }

    private static func same(_ pending: String?, _ text: String) -> Bool {
        pending.map { $0.utf8.elementsEqual(text.utf8) } ?? false
    }

    /// Drops the field name being typed (Escape): the field keeps the name it has.
    public mutating func revertPendingKey(for id: NodeID) {
        nodes[id]?.pendingKey = nil
        nodes[id]?.keyError = nil
    }

    /// Drops the value being typed (Escape): the field keeps the value it has.
    public mutating func revertPendingText(for id: NodeID) {
        nodes[id]?.pendingText = nil
        nodes[id]?.textError = nil
    }

    /// Renames the node to the field name being typed. A name that can't be used stays, with its error.
    public mutating func commitKey(for id: NodeID) throws(EditError) {
        guard let key = nodes[id]?.pendingKey else { return }
        do throws(EditError) {
            try rename(id, to: key)
            nodes[id]?.pendingKey = nil
        } catch {
            nodes[id]?.keyError = error
            throw error
        }
    }

    /// Applies every typed value and field name (before saving, or switching to raw EJSON). Returns false when one
    /// doesn't validate; it stays with its error.
    @discardableResult
    public mutating func commitPendingEdits(timeZone: TimeZone = .gmt) -> Bool {
        var succeeded = true
        for id in nodes.keys.sorted() {
            if nodes[id]?.pendingKey != nil {
                do { try commitKey(for: id) } catch { succeeded = false }
            }
            if nodes[id]?.pendingText != nil {
                do { try commitText(for: id, timeZone: timeZone) } catch { succeeded = false }
            }
        }
        return succeeded
    }

    /// Replaces the node's value (date pickers, pasted values). Containers get new child rows.
    public mutating func setValue(_ value: BSONValue, for id: NodeID) throws(EditError) {
        _ = try editableNode(id)
        replaceValue(of: id, with: value)
    }

    /// Converts the value for the type menu; throws when the conversion isn't exact.
    public mutating func changeType(
        of id: NodeID, to type: BSONEditType, nowMillis: Int64 = EditableValue.currentMillis()
    ) throws(EditError) {
        let node = try editableNode(id)
        let converted = EditableValue.convert(currentValue(of: node), to: type, nowMillis: nowMillis)
        switch converted {
        case .success(let value): replaceValue(of: id, with: value)
        case .failure(let error): throw error
        }
    }

    /// "Replace with empty value": switches the type and discards the old value.
    public mutating func replaceWithDefault(
        of id: NodeID, type: BSONEditType, nowMillis: Int64 = EditableValue.currentMillis()
    ) throws(EditError) {
        _ = try editableNode(id)
        guard type != .other else { throw .readOnly(.other) }
        replaceValue(of: id, with: EditableValue.defaultValue(for: type, nowMillis: nowMillis))
    }

    public mutating func rename(_ id: NodeID, to key: String) throws(EditError) {
        let node = try editableNode(id)
        guard parentType(of: node) != .array else { throw .invalidOperation }
        guard !key.contains("\0") else { throw .keyContainsNUL }
        // By bytes: a rename to another Unicode normalization of the same name is a rename for MongoDB.
        guard !node.key.utf8.elementsEqual(key.utf8) else { return }
        nodes[id]?.key = key
        markDirty(node.parent)
    }

    // MARK: - Structure

    /// Adds a field to an object (or the top level when `parent` is nil), after `sibling` or at the end.
    /// Without a name, a unique `field`, `field2`, … is chosen.
    @discardableResult
    public mutating func addField(
        named key: String? = nil, value: BSONValue = "", in parent: NodeID? = nil, after sibling: NodeID? = nil
    ) throws(EditError) -> NodeID {
        if let parent { guard nodes[parent]?.type == .object else { throw .invalidOperation } }
        if let key, key.contains("\0") { throw .keyContainsNUL }
        let name = key ?? uniqueKey(in: parent)
        return try insertChild(key: name, value: value, parent: parent, after: sibling)
    }

    /// Adds an element to an array, after `sibling` or at the end.
    @discardableResult
    public mutating func addElement(
        _ value: BSONValue = "", to array: NodeID, after sibling: NodeID? = nil
    ) throws(EditError) -> NodeID {
        guard let node = nodes[array], node.type == .array else { throw .invalidOperation }
        return try insertChild(key: String(node.children.count), value: value, parent: array, after: sibling)
    }

    public mutating func delete(_ id: NodeID) throws(EditError) {
        let node = try editableNode(id)
        removeSubtree(id)
        updateChildren(of: node.parent) { $0.removeAll { $0 == id } }
    }

    /// Moves the node one position up among its siblings. Returns false at the top.
    @discardableResult
    public mutating func moveUp(_ id: NodeID) throws(EditError) -> Bool {
        try move(id, by: -1)
    }

    /// Moves the node one position down among its siblings. Returns false at the bottom.
    @discardableResult
    public mutating func moveDown(_ id: NodeID) throws(EditError) -> Bool {
        try move(id, by: 1)
    }

    // MARK: - Internals

    private func editableNode(_ id: NodeID) throws(EditError) -> Node {
        guard let node = nodes[id] else { throw .invalidOperation }
        if lockIdentifier, node.parent == nil, node.key == "_id" { throw .identifierLocked }
        return node
    }

    private func parentType(of node: Node) -> BSONEditType? {
        node.parent.flatMap { nodes[$0]?.type }
    }

    private func currentValue(of node: Node) -> BSONValue {
        node.type.isContainer ? build(node.id) : node.value
    }

    private func build(_ id: NodeID) -> BSONValue {
        guard let node = nodes[id] else { return .null }
        switch node.type {
        case .object where node.isDirty:
            return .document(DocumentUpdate.document(node.children.map { (nodes[$0]?.key ?? "", build($0)) }))
        case .array where node.isDirty:
            return .array(BSONDocument(array: node.children.map(build)))
        default:
            return node.value
        }
    }

    private mutating func insertNode(key: String, value: BSONValue, parent: NodeID?) -> NodeID {
        let id = NodeID(raw: nextID)
        nextID += 1
        let type = BSONEditType(of: value)
        nodes[id] = Node(
            id: id, parent: parent, key: key, value: value, type: type, children: [], loadedKey: isLoading ? key : nil)
        switch value {
        case .document(let doc), .array(let doc):
            var children: [NodeID] = []
            for element in doc { children.append(insertNode(key: element.key, value: element.value, parent: id)) }
            nodes[id]?.children = children
        default:
            break
        }
        return id
    }

    private mutating func insertChild(
        key: String, value: BSONValue, parent: NodeID?, after sibling: NodeID?
    ) throws(EditError) -> NodeID {
        let siblings = children(of: parent)
        var position = siblings.endIndex
        if let sibling {
            guard let index = siblings.firstIndex(of: sibling) else { throw .invalidOperation }
            position = index + 1
        }
        let id = insertNode(key: key, value: value, parent: parent)
        updateChildren(of: parent) { $0.insert(id, at: position) }
        return id
    }

    private mutating func replaceValue(of id: NodeID, with value: BSONValue) {
        guard let node = nodes[id] else { return }
        for child in node.children { removeSubtree(child) }
        let replacement = insertNode(key: node.key, value: value, parent: node.parent)
        guard var fresh = nodes.removeValue(forKey: replacement) else { return }
        // Keep the node's id so the tree keeps its selection, and a field name still being typed; adopt the new
        // children.
        fresh = Node(
            id: id, parent: node.parent, key: node.key, value: value, type: fresh.type, children: fresh.children,
            pendingKey: node.pendingKey, keyError: node.keyError, loadedKey: node.loadedKey)
        for child in fresh.children { nodes[child]?.parent = id }
        nodes[id] = fresh
        markDirty(node.parent)
    }

    private mutating func removeSubtree(_ id: NodeID) {
        guard let node = nodes.removeValue(forKey: id) else { return }
        for child in node.children { removeSubtree(child) }
    }

    private mutating func updateChildren(of parent: NodeID?, _ change: (inout [NodeID]) -> Void) {
        if let parent {
            if var children = nodes[parent]?.children {
                change(&children)
                nodes[parent]?.children = children
            }
        } else {
            change(&rootIDs)
        }
        markDirty(parent)
    }

    private mutating func move(_ id: NodeID, by offset: Int) throws(EditError) -> Bool {
        guard let node = nodes[id] else { throw .invalidOperation }
        let siblings = children(of: node.parent)
        guard let index = siblings.firstIndex(of: id), siblings.indices.contains(index + offset) else { return false }
        updateChildren(of: node.parent) { $0.swapAt(index, index + offset) }
        return true
    }

    /// Marks `id` and its ancestors (and the document) as changed.
    private mutating func markDirty(_ id: NodeID?) {
        isDirty = true
        var current = id
        while let id = current, nodes[id] != nil {
            nodes[id]?.isDirty = true
            current = nodes[id]?.parent
        }
    }

    private func uniqueKey(in parent: NodeID?) -> String {
        let existing = Set(children(of: parent).compactMap { nodes[$0]?.key })
        let base = String(localized: "editableDocument.field", defaultValue: "field")
        var candidate = base
        var suffix = 2
        while existing.contains(candidate) {
            candidate = "\(base)\(suffix)"
            suffix += 1
        }
        return candidate
    }
}
