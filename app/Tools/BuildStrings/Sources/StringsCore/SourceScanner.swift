import Foundation

/// One `String(localized: "key", defaultValue: "…")` in the code.
public struct Usage: Equatable {
    public var key: String
    /// The default value with interpolations replaced by the placeholder marker; nil for multi-line literals.
    public var defaultValue: String?
    public var file: String
    public var line: Int
}

/// A `localized:` call that still uses English text as its key.
public struct EnglishKey: Equatable {
    public var text: String
    public var file: String
    public var line: Int
}

/// Finds localized strings in Swift source. It reads string literals the way the compiler does (escapes and
/// interpolations, including string literals nested inside interpolations) without needing a build.
public enum SourceScanner {
    /// Dotted keys: `area.name`, `suite.area.name`.
    nonisolated(unsafe) static let keyPattern = /^[a-z][A-Za-z0-9]*(\.[A-Za-z0-9]+)+$/

    /// SwiftUI views whose first, unlabeled argument is a `LocalizedStringKey`: a string literal there is looked up
    /// as an English key (`Text("Hello")`), the same mistake as `String(localized: "Hello")`.
    static let textViews: Set<String> = [
        "Button", "ColorPicker", "CommandMenu", "ContentUnavailableView", "ControlGroup", "DatePicker",
        "DisclosureGroup", "GroupBox", "Label", "LabeledContent", "Link", "Menu", "MenuBarExtra", "NavigationLink",
        "Picker", "ProgressView", "SecureField", "Section", "ShareLink", "Stepper", "Tab", "TableColumn", "Text",
        "TextField", "Toggle", "Window", "WindowGroup",
    ]
    /// Modifiers that take one the same way (`.help("…")`).
    static let textModifiers: Set<String> = [
        "accessibilityHint", "accessibilityLabel", "accessibilityValue", "alert", "badge", "confirmationDialog", "help",
        "navigationSubtitle", "navigationTitle",
    ]

    public static func scan(_ source: String, file: String) -> (usages: [Usage], englishKeys: [EnglishKey]) {
        let chars = Array(source.unicodeScalars)
        var usages: [Usage] = []
        var english: [EnglishKey] = []
        var i = 0
        var line = 1
        while i < chars.count {
            let c = chars[i]
            if c == "\n" { line += 1 }
            // Skip comments and ordinary literals so their contents are never mistaken for calls.
            if c == "/", i + 1 < chars.count, chars[i + 1] == "/" {
                while i < chars.count, chars[i] != "\n" { i += 1 }
                continue
            }
            if c == "/", i + 1 < chars.count, chars[i + 1] == "*" {
                let end = blockCommentEnd(chars, i)
                line += chars[i..<end].filter { $0 == "\n" }.count
                i = end
                continue
            }
            if c == "\"" {
                let end = literalEnd(chars, i)
                nested(chars, i, end, line: line, file: file, usages: &usages, english: &english)
                line += chars[i..<end].filter { $0 == "\n" }.count
                i = end
                continue
            }
            if let text = bareTextLiteral(chars, i) {
                english.append(EnglishKey(text: text, file: file, line: line))
            }
            guard matches(chars, i, "localized:") else {
                i += 1
                continue
            }
            let callLine = line
            var j = skipSpace(chars, i + "localized:".count, line: &line)
            guard j < chars.count, chars[j] == "\"" else {
                i = j
                continue
            }
            let keyStart = j
            let keyEnd = literalEnd(chars, j)
            let keyText = contents(chars, j, keyEnd)
            line += chars[j..<keyEnd].filter { $0 == "\n" }.count
            j = skipSpace(chars, keyEnd, line: &line)
            var defaultValue: String?
            var hasDefault = false
            if j < chars.count, chars[j] == "," {
                var k = skipSpace(chars, j + 1, line: &line)
                if matches(chars, k, "defaultValue:") {
                    hasDefault = true
                    k = skipSpace(chars, k + "defaultValue:".count, line: &line)
                    if k < chars.count, chars[k] == "\"" {
                        let end = literalEnd(chars, k)
                        defaultValue = normalized(chars, k, end)
                        nested(chars, k, end, line: line, file: file, usages: &usages, english: &english)
                        line += chars[k..<end].filter { $0 == "\n" }.count
                        k = end
                    }
                }
                j = k
            }
            if let keyText, keyText.wholeMatch(of: keyPattern) != nil, hasDefault {
                usages.append(Usage(key: keyText, defaultValue: defaultValue, file: file, line: callLine))
            } else if let keyText, normalized(chars, keyStart, keyEnd)?.contains(where: \.isLetter) == true {
                english.append(EnglishKey(text: keyText, file: file, line: callLine))
            }
            i = j
        }
        return (usages, english)
    }

    /// Scans the code inside a literal's interpolations: `"Edit \(name ?? String(localized: "…"))"`.
    static func nested(
        _ chars: [Unicode.Scalar], _ start: Int, _ end: Int, line: Int, file: String, usages: inout [Usage],
        english: inout [EnglishKey]
    ) {
        var i = start + (isTriple(chars, start) ? 3 : 1)
        while i < end {
            if chars[i] == "\\", i + 1 < end, chars[i + 1] == "(" {
                let close = interpolationEnd(chars, i + 2)
                var code = String.UnicodeScalarView()
                code.append(contentsOf: chars[(i + 2)..<max(i + 2, close - 1)])
                let inner = scan(String(code), file: file)
                usages += inner.usages.map {
                    Usage(key: $0.key, defaultValue: $0.defaultValue, file: file, line: line + $0.line - 1)
                }
                english += inner.englishKeys.map { EnglishKey(text: $0.text, file: file, line: line + $0.line - 1) }
                i = close
                continue
            }
            i += chars[i] == "\\" ? 2 : 1
        }
    }

    /// The literal text when `chars[i]` starts a call of a text view or modifier whose first argument is a string
    /// literal with letters in it (`Text("Hello")`, `.help("Refresh")`). Labeled first arguments
    /// (`Text(verbatim:)`) and literals without letters (`Text("\(count)")`) aren't translatable text.
    static func bareTextLiteral(_ chars: [Unicode.Scalar], _ i: Int) -> String? {
        guard isIdentifier(chars[i]), i == 0 || !isIdentifier(chars[i - 1]) else { return nil }
        var j = i
        while j < chars.count, isIdentifier(chars[j]) { j += 1 }
        var name = String.UnicodeScalarView()
        name.append(contentsOf: chars[i..<j])
        let isModifier = i > 0 && chars[i - 1] == "."
        guard textViews.contains(String(name)) || (isModifier && textModifiers.contains(String(name))) else {
            return nil
        }
        var ignoredLines = 0
        var k = skipSpace(chars, j, line: &ignoredLines)
        guard k < chars.count, chars[k] == "(" else { return nil }
        k = skipSpace(chars, k + 1, line: &ignoredLines)
        guard k < chars.count, chars[k] == "\"" else { return nil }
        let end = literalEnd(chars, k)
        guard isTriple(chars, k) else {
            guard normalized(chars, k, end)?.contains(where: { $0.isLetter }) == true else { return nil }
            return contents(chars, k, end)
        }
        var text = String.UnicodeScalarView()
        text.append(contentsOf: chars[(k + 3)..<max(k + 3, end - 3)])
        let trimmed = String(text).trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.contains(where: { $0.isLetter }) ? trimmed : nil
    }

    static func isIdentifier(_ c: Unicode.Scalar) -> Bool {
        c == "_" || c.properties.isAlphabetic || ("0"..."9").contains(c)
    }

    /// The index just past the block comment opening at `start` (Swift block comments nest).
    static func blockCommentEnd(_ chars: [Unicode.Scalar], _ start: Int) -> Int {
        var depth = 0
        var i = start
        while i + 1 < chars.count {
            if chars[i] == "/", chars[i + 1] == "*" {
                depth += 1
                i += 2
            } else if chars[i] == "*", chars[i + 1] == "/" {
                depth -= 1
                i += 2
                if depth == 0 { return i }
            } else {
                i += 1
            }
        }
        return chars.count
    }

    // MARK: Literals

    static func matches(_ chars: [Unicode.Scalar], _ i: Int, _ word: String) -> Bool {
        let scalars = Array(word.unicodeScalars)
        guard i + scalars.count <= chars.count else { return false }
        if i > 0, chars[i - 1].properties.isAlphabetic { return false }
        return Array(chars[i..<(i + scalars.count)]) == scalars
    }

    static func skipSpace(_ chars: [Unicode.Scalar], _ start: Int, line: inout Int) -> Int {
        var i = start
        while i < chars.count, chars[i] == " " || chars[i] == "\n" || chars[i] == "\t" {
            if chars[i] == "\n" { line += 1 }
            i += 1
        }
        return i
    }

    static func isTriple(_ chars: [Unicode.Scalar], _ i: Int) -> Bool {
        i + 2 < chars.count && chars[i] == "\"" && chars[i + 1] == "\"" && chars[i + 2] == "\""
    }

    /// The index just past the literal that opens at `start`.
    static func literalEnd(_ chars: [Unicode.Scalar], _ start: Int) -> Int {
        let triple = isTriple(chars, start)
        var i = start + (triple ? 3 : 1)
        while i < chars.count {
            let c = chars[i]
            if c == "\\" {
                if i + 1 < chars.count, chars[i + 1] == "(" {
                    i = interpolationEnd(chars, i + 2)
                } else {
                    i += 2
                }
                continue
            }
            if triple, isTriple(chars, i) { return i + 3 }
            if !triple, c == "\"" { return i + 1 }
            if !triple, c == "\n" { return i }  // unterminated: stop at the line end
            i += 1
        }
        return chars.count
    }

    static func interpolationEnd(_ chars: [Unicode.Scalar], _ start: Int) -> Int {
        var depth = 1
        var i = start
        while i < chars.count, depth > 0 {
            let c = chars[i]
            if c == "\"" {
                i = literalEnd(chars, i)
                continue
            }
            if c == "(" { depth += 1 }
            if c == ")" { depth -= 1 }
            i += 1
        }
        return i
    }

    /// A single-line literal's exact text (for keys, which never have escapes or interpolations).
    static func contents(_ chars: [Unicode.Scalar], _ start: Int, _ end: Int) -> String? {
        guard !isTriple(chars, start), end - start >= 2 else { return nil }
        var s = String.UnicodeScalarView()
        s.append(contentsOf: chars[(start + 1)..<(end - 1)])
        return String(s)
    }

    /// A single-line literal's value, with escapes resolved and each interpolation replaced by the placeholder
    /// marker. Multi-line literals aren't compared (nil).
    static func normalized(_ chars: [Unicode.Scalar], _ start: Int, _ end: Int) -> String? {
        guard !isTriple(chars, start) else { return nil }
        var out = String.UnicodeScalarView()
        var i = start + 1
        while i < end - 1 {
            let c = chars[i]
            guard c == "\\", i + 1 < end - 1 else {
                out.append(c)
                i += 1
                continue
            }
            let next = chars[i + 1]
            switch next {
            case "(":
                out.append("\u{FFFC}")
                i = interpolationEnd(chars, i + 2)
                continue
            case "n": out.append("\n")
            case "t": out.append("\t")
            case "0": out.append("\0")
            case "u":
                // \u{XXXX}
                var j = i + 3
                var hex = ""
                while j < end, chars[j] != "}" {
                    hex.unicodeScalars.append(chars[j])
                    j += 1
                }
                if let value = UInt32(hex, radix: 16), let scalar = Unicode.Scalar(value) { out.append(scalar) }
                i = j + 1
                continue
            default: out.append(next)
            }
            i += 2
        }
        return String(out)
    }
}
