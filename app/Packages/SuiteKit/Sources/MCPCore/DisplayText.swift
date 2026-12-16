import Foundation

/// Text a peer chose (a client's name, names and values an agent sent) made safe to show in the app's UI, for
/// example in an approval prompt. Nothing here changes what runs; it only changes what is drawn.
public enum DisplayText {
    /// Combining marks kept after each character. Real text stacks few (Vietnamese and Thai two, Tibetan three);
    /// hundreds of stacked marks draw far above and below their line and can paint over neighbouring rows.
    public static let maxMarksPerCharacter = 3

    /// One line: control, format and bidi characters removed, runs of whitespace (line breaks included) collapsed to
    /// one space, combining marks capped per character, and at most `limit` Unicode scalars, the cut marked "…".
    /// Scalars, not Characters: one Character can carry any number of marks.
    public static func line(_ text: String, limit: Int) -> String {
        var scalars: [Unicode.Scalar] = []
        var marks = 0
        var pendingSpace = false
        for scalar in text.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator:
                pendingSpace = pendingSpace || scalar.properties.isWhitespace
                continue
            case .spaceSeparator:
                pendingSpace = true
                continue
            default:
                break
            }
            if pendingSpace, !scalars.isEmpty {
                scalars.append(" ")
                marks = 0
            }
            pendingSpace = false
            guard keep(scalar, marks: &marks) else { continue }
            scalars.append(scalar)
        }
        guard scalars.count > limit else { return String(String.UnicodeScalarView(scalars)) }
        return String(String.UnicodeScalarView(scalars.prefix(max(0, limit - 1)))) + "…"
    }

    /// Text shown as a block, such as an operation to approve: line breaks and tabs kept, combining marks capped per
    /// character, and other control and invisible format characters (bidi overrides, zero-width spaces) shown as a
    /// visible `‹U+202E›`, so they can't reorder or hide the text around them. Shortened only with a `limit` (Unicode
    /// scalars drawn, the cut marked "…"): what's approved is always shown whole, a log entry needn't be.
    public static func block(_ text: String, limit: Int? = nil) -> String {
        var result = String.UnicodeScalarView()
        var marks = 0
        // Counted alongside: a scalar view's `count` walks the whole view.
        var drawn = 0
        // The scalars of what was appended last: a marker goes whole or not at all.
        var last = 0
        let budget = limit.map { max(1, $0) } ?? .max
        /// What fits, with room made for the "…" that marks the cut.
        func cut() -> String {
            if drawn >= budget { result.removeLast(last) }
            return String(result) + "…"
        }
        for scalar in text.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control where scalar == "\n" || scalar == "\r" || scalar == "\t":
                marks = 0
                guard drawn < budget else { return cut() }
                drawn += 1
                last = 1
                result.append(scalar)
            case .control, .format, .lineSeparator, .paragraphSeparator:
                marks = 0
                let marker = "‹U+\(String(scalar.value, radix: 16, uppercase: true))›".unicodeScalars
                let size = marker.count
                guard drawn + size <= budget else { return cut() }
                drawn += size
                last = size
                result.append(contentsOf: marker)
            default:
                guard keep(scalar, marks: &marks) else { continue }
                guard drawn < budget else { return cut() }
                drawn += 1
                last = 1
                result.append(scalar)
            }
        }
        return String(result)
    }

    /// Whether to keep `scalar`, counting the combining marks after the current character.
    private static func keep(_ scalar: Unicode.Scalar, marks: inout Int) -> Bool {
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark:
            guard marks < maxMarksPerCharacter else { return false }
            marks += 1
            return true
        default:
            marks = 0
            return true
        }
    }
}
