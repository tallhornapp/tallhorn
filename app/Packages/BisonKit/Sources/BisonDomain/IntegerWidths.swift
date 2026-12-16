import BSONCore

/// Relaxed Extended JSON writes an Int64 as a plain number, and a plain number that fits in 32 bits parses back as
/// Int32. Text edited in relaxed form (the raw document editor) would silently change every such field's type, and
/// the diff would then rewrite fields the user never touched. This puts each integer back to the width it had in
/// the original document, in the same element: the field with the same name, or the array element the edited one
/// corresponds to.
public enum IntegerWidths {
    public static func restoring(_ edited: BSONDocument, like original: BSONDocument) -> BSONDocument {
        // Names match by bytes; with duplicate names the first one counts, as in a lookup.
        var before: [FieldName: BSONValue] = [:]
        for element in original where before[FieldName(element.key)] == nil {
            before[FieldName(element.key)] = element.value
        }
        let elements = edited.map { element -> (String, BSONValue) in
            (element.key, restoring(element.value, like: before[FieldName(element.key)]))
        }
        return (try? BSONDocument(elements)) ?? edited
    }

    static func restoring(_ value: BSONValue, like original: BSONValue?) -> BSONValue {
        switch (value, original) {
        case (.int32(let number), .int64?):
            return .int64(Int64(number))
        // A whole number typed where a Double was (19.99 → 20) stays a Double: relaxed text writes a Double's own
        // whole values as `20.0`, so a bare `20` there is a new value, not a new type.
        case (.int32(let number), .double?):
            return .double(Double(number))
        case (.int64(let number), .double?):
            return Double(exactly: number).map(BSONValue.double) ?? value
        case (.document(let document), .document(let before)?):
            return .document(restoring(document, like: before))
        case (.array(let array), .array(let before)?):
            // Only an Int64 or a Double has something to restore; skip the matching otherwise (it runs on every
            // keystroke in raw mode).
            guard containsInt64(before) else { return value }
            var values = array.values
            let old = before.values
            // Each element becomes a small integer once, so the alignment compares integers, not encoded values.
            var ids: [BSONValue: Int] = [:]
            func id(_ value: BSONValue) -> Int {
                let key = widened(value)
                if let known = ids[key] { return known }
                ids[key] = ids.count
                return ids.count - 1
            }
            for (index, match) in matches(values.map(id), old.map(id)) {
                values[index] = restoring(values[index], like: old[match])
            }
            return .array(BSONDocument(array: values))
        default:
            return value
        }
    }

    // MARK: - Matching array elements

    static func containsInt64(_ document: BSONDocument) -> Bool {
        document.contains { element in
            switch element.value {
            case .int64, .double: true
            case .document(let nested), .array(let nested): containsInt64(nested)
            default: false
            }
        }
    }

    /// The value with every Int32 widened to Int64, so elements that differ only in integer width compare equal.
    static func widened(_ value: BSONValue) -> BSONValue {
        switch value {
        case .int32(let number): .int64(Int64(number))
        case .document(let document):
            .document((try? BSONDocument(document.map { ($0.key, widened($0.value)) })) ?? document)
        case .array(let array): .array(BSONDocument(array: array.values.map(widened)))
        default: value
        }
    }

    /// The longest common subsequence is computed only below this many table cells (time and memory are quadratic).
    static let maxTableCells = 1_000_000

    /// Which original element each edited element corresponds to (edited index → original index):
    /// 1. elements equal apart from integer width, in order (a longest common subsequence, after the common prefix
    ///    and suffix), anchor the alignment;
    /// 2. an element moved elsewhere finds an unmatched original element with the same value;
    /// 3. between anchors, a run of remaining edited elements as long as the remaining original run was edited in
    ///    place, and pairs up by position.
    /// Anything else — inserted elements, or runs whose length changed — keeps the width it was typed with, so a
    /// width never moves onto another element.
    static func matches(_ edited: [Int], _ original: [Int]) -> [Int: Int] {
        var result: [Int: Int] = [:]
        var start = 0
        while start < edited.count, start < original.count, edited[start] == original[start] {
            result[start] = start
            start += 1
        }
        var editedEnd = edited.count
        var originalEnd = original.count
        while editedEnd > start, originalEnd > start, edited[editedEnd - 1] == original[originalEnd - 1] {
            editedEnd -= 1
            originalEnd -= 1
            result[editedEnd] = originalEnd
        }

        var anchors: [(edited: Int, original: Int)] = []
        if (editedEnd - start) * (originalEnd - start) <= maxTableCells {
            anchors = longestCommonSubsequence(edited[start..<editedEnd], original[start..<originalEnd])
        }
        for anchor in anchors { result[anchor.edited] = anchor.original }

        var unmatchedByValue: [Int: [Int]] = [:]
        let anchored = Set(result.values)
        for index in start..<originalEnd where !anchored.contains(index) {
            unmatchedByValue[original[index], default: []].append(index)
        }
        var moved = Set<Int>()
        for index in start..<editedEnd where result[index] == nil {
            guard var candidates = unmatchedByValue[edited[index]], !candidates.isEmpty else { continue }
            let match = candidates.removeFirst()
            unmatchedByValue[edited[index]] = candidates
            result[index] = match
            moved.insert(match)
        }

        let bounds = [(edited: start - 1, original: start - 1)] + anchors + [(edited: editedEnd, original: originalEnd)]
        for (lower, upper) in zip(bounds, bounds.dropFirst()) {
            let editedRun = (lower.edited + 1..<upper.edited).filter { result[$0] == nil }
            let originalRun = (lower.original + 1..<upper.original).filter {
                !anchored.contains($0) && !moved.contains($0)
            }
            guard editedRun.count == originalRun.count else { continue }
            for (index, match) in zip(editedRun, originalRun) { result[index] = match }
        }
        return result
    }

    /// Matched index pairs of one longest common subsequence, in order (indices are the slices' own).
    static func longestCommonSubsequence(_ a: ArraySlice<Int>, _ b: ArraySlice<Int>) -> [(
        edited: Int, original: Int
    )] {
        let n = a.count
        let m = b.count
        guard n > 0, m > 0 else { return [] }
        let first = (a: a.startIndex, b: b.startIndex)
        // lengths[i * (m + 1) + j]: the LCS length of a[i...] and b[j...].
        var lengths = [Int32](repeating: 0, count: (n + 1) * (m + 1))
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                lengths[i * (m + 1) + j] =
                    a[first.a + i] == b[first.b + j]
                    ? lengths[(i + 1) * (m + 1) + j + 1] + 1
                    : max(lengths[(i + 1) * (m + 1) + j], lengths[i * (m + 1) + j + 1])
            }
        }
        var pairs: [(edited: Int, original: Int)] = []
        var i = 0
        var j = 0
        while i < n, j < m {
            if a[first.a + i] == b[first.b + j] {
                pairs.append((first.a + i, first.b + j))
                i += 1
                j += 1
            } else if lengths[(i + 1) * (m + 1) + j] >= lengths[i * (m + 1) + j + 1] {
                i += 1
            } else {
                j += 1
            }
        }
        return pairs
    }
}
