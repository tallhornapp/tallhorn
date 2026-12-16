import BSONCore
import Foundation

/// BSON values as JavaScript source for the prelude's `fromShell`: mongosh shell syntax, with changes that keep values
/// exact in JavaScript:
/// - every key is a quoted string, and `__proto__` a computed key, so a document's own `__proto__` field stays a
///   field instead of setting the object's prototype;
/// - regular expressions go through `bsonRegExp(pattern, options)`, which remembers the exact BSON pattern (a
///   JavaScript `RegExp` rewrites `a/b` as `a\/b` and an empty pattern as `(?:)`);
/// - a whole-number double is a `Double` object, which stays a double wherever the script puts it (a JavaScript number
///   can't tell 5.0 from 5, and a whole number goes back as Int32); other doubles are plain numbers;
/// - a document with integer-like keys records its key order through `__doc`, since JavaScript lists those keys
///   first, in numeric order.
enum ScriptSyntax {
    static func render(_ value: BSONValue) -> String {
        var output = ""
        write(value, into: &output, depth: 0)
        return output
    }

    private static func write(_ value: BSONValue, into output: inout String, depth: Int) {
        switch value {
        case .document(let document):
            // Decoded once: the keys are checked for ones JavaScript would reorder, then written.
            let elements = Array(document)
            let keepsOrder = elements.contains { isIndexLike($0.key) }
            if keepsOrder { output += "__doc(" }
            output += "{"
            for (index, element) in elements.enumerated() {
                if index > 0 { output += ", " }
                output += key(element.key) + ": "
                write(element.value, into: &output, depth: depth + 1)
            }
            output += "}"
            if keepsOrder {
                output += ", [" + elements.map { ShellSyntax.quoted($0.key) }.joined(separator: ", ") + "])"
            }
        case .array(let array):
            output += "["
            for (index, element) in array.enumerated() {
                if index > 0 { output += ", " }
                write(element.value, into: &output, depth: depth + 1)
            }
            output += "]"
        case .double(let number):
            output += javaScriptDouble(number)
        case .regex(let regex):
            output += "RegExp(\(ShellSyntax.quoted(regex.pattern)), \(ShellSyntax.quoted(regex.options)))"
        case .codeWithScope(let code, let scope):
            output += "Code(\(ShellSyntax.quoted(code)), "
            write(.document(scope), into: &output, depth: depth + 1)
            output += ")"
        default:
            output += ShellSyntax.render(value)
        }
    }

    static func key(_ key: String) -> String {
        key == "__proto__" ? "[\"__proto__\"]" : ShellSyntax.quoted(key)
    }

    /// A double as JavaScript that reads back exactly the same value: a whole number (-0 included) as a `Double`
    /// object, anything else as a number literal.
    private static func javaScriptDouble(_ number: Double) -> String {
        if number.isNaN { return "NaN" }
        if number.isInfinite { return number < 0 ? "-Infinity" : "Infinity" }
        guard number == number.rounded(.towardZero) else { return "\(number)" }
        if number == 0 { return number.sign == .minus ? "Double(-0)" : "Double(0)" }
        // Digits while they fit an Int64; past that Swift's shortest form ("1e+20") is valid JavaScript too.
        if let whole = Int64(exactly: number) { return "Double(\(whole))" }
        return "Double(\(number))"
    }

    /// Keys JavaScript enumerates before all others (array indices), which would reorder a document.
    static func isIndexLike(_ key: String) -> Bool {
        !key.isEmpty && key.utf8.allSatisfy { $0 >= 0x30 && $0 <= 0x39 }
    }
}
