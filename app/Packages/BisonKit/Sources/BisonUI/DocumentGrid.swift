import BSONCore
import BisonDomain
import BisonFeatures
import SuiteDesign
import SuiteUI

/// Turns a page of BSON documents into grid cells. Runs off the main actor: previews for a 500-row page
/// of wide documents are built once per page, never during scrolling.
nonisolated enum DocumentGrid {
    static let maxColumns = 500

    @concurrent
    static func make(from documents: [BSONDocument], revision: Int) async -> GridData {
        build(from: documents, revision: revision)
    }

    /// Columns are the union of top-level keys in first-seen order, with `_id` first; capped at `maxColumns`, and the
    /// rest counted (`omittedColumnCount`) so the table can say it's partial (QA F-M5-5). Rows carry their document's
    /// identity (`DocumentsModel.rowID`), so edits and cell copies find the right document.
    static func build(from documents: [BSONDocument], revision: Int) -> GridData {
        var keys: [String] = []
        var seen = Set<String>()
        var omitted = 0
        for document in documents {
            for key in document.keys where seen.insert(key).inserted {
                if keys.count < maxColumns { keys.append(key) } else { omitted += 1 }
            }
        }
        if let idIndex = keys.firstIndex(of: "_id"), idIndex > 0 { keys.insert(keys.remove(at: idIndex), at: 0) }

        let rowIDs = documents.map(DocumentsModel.rowID(of:))
        let rows: [[GridCell?]] = documents.indices.map { index in
            var values: [String: BSONValue] = [:]
            for element in documents[index] where values[element.key] == nil { values[element.key] = element.value }
            let cells = keys.map { key in values[key].map(cell) }
            // An edit finds its document by `_id`: without one (an `{_id: 0}` projection) nothing can be edited.
            guard rowIDs[index] == nil else { return cells }
            return cells.map { cell in
                cell.map { readOnly in
                    var readOnly = readOnly
                    readOnly.editText = nil
                    return readOnly
                }
            }
        }
        var numeric = Array(repeating: true, count: keys.count)
        for row in rows {
            for (index, value) in row.enumerated() where value != nil && value?.kind != .number {
                numeric[index] = false
            }
        }
        let columns = keys.enumerated().map { index, key in
            GridColumn(
                id: key, title: DisplayFormatter.key(key), width: key == "_id" ? 210 : numeric[index] ? 90 : 170,
                isNumeric: numeric[index])
        }
        return GridData(
            revision: revision, columns: columns, rows: rows, rowIDs: rowIDs, omittedColumnCount: omitted)
    }

    /// Scalars that keep their type when edited as text can be edited in place (EDT-04); dates in local time.
    /// The copy text is exact, as in a TSV copy: strings as they are, everything else as shell syntax (DOC-06).
    static func cell(_ value: BSONValue) -> GridCell {
        let text = DisplayFormatter.preview(value)
        let type = BSONEditType(of: value)
        let copyText: String
        if case .string(let string) = value {
            copyText = string
        } else {
            copyText = ShellSyntax.render(value, style: .compact)
        }
        return GridCell(
            text: text, kind: kind(of: value), accessibilityLabel: "\(text), \(value.typeName)",
            editText: type.isTextEditable && !type.isContainer
                ? EditableValue.editText(for: value, timeZone: .current) : nil,
            copyText: copyText == text ? nil : copyText)
    }

    static func kind(of value: BSONValue) -> ValueKind {
        switch value {
        case .string, .symbol, .regex: .string
        case .double, .int32, .int64, .decimal128: .number
        case .date, .timestamp: .date
        case .objectId, .dbPointer: .identifier
        case .bool: .boolean
        case .null, .undefined: .null
        case .binary: .binary
        case .document, .codeWithScope: .object
        case .array: .array
        case .code, .minKey, .maxKey: .other
        }
    }
}
