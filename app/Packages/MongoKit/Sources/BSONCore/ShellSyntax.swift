import Foundation

/// Renders BSON as mongosh / Compass query-bar syntax that parses back to the **same types**:
/// int32 → `1`, integral double → `Double(1)`, int64 → `NumberLong("…")`, decimal → `NumberDecimal("…")`,
/// dates → `ISODate("…")`, UUIDs → `UUID("…")`, other binary → `BinData(subtype, "base64")`.
public enum ShellSyntax {
    public enum Style: Sendable {
        /// Single line: `{ a: 1, b: [ 2, 3 ] }`.
        case compact
        /// Indented with the given number of spaces per level.
        case pretty(indent: Int)
    }

    public static func render(_ document: BSONDocument, style: Style = .pretty(indent: 2)) -> String {
        var output = ""
        write(.document(document), into: &output, style: style, level: 0)
        return output
    }

    public static func render(_ value: BSONValue, style: Style = .compact) -> String {
        var output = ""
        write(value, into: &output, style: style, level: 0)
        return output
    }

    /// The start of `render(value, style:)`: writing stops once the text passes `budget` UTF-8 bytes (at the next
    /// element), so a preview of a huge value costs about the budget, not the value. The text is cut short, unbalanced,
    /// when it's longer than `budget`.
    public static func render(_ value: BSONValue, style: Style = .compact, budget: Int) -> String {
        var output = ""
        write(value, into: &output, style: style, level: 0, budget: budget)
        return output
    }

    private static func write(
        _ value: BSONValue, into output: inout String, style: Style, level: Int, budget: Int = .max
    ) {
        switch value {
        case .document(let doc):
            writeContainer(
                doc.map { (key($0.key), $0.value) }, open: "{", close: "}", into: &output, style: style,
                level: level, budget: budget)
        case .array(let doc):
            writeContainer(
                doc.map { (nil, $0.value) }, open: "[", close: "]", into: &output, style: style,
                level: level, budget: budget)
        case .codeWithScope(let code, let scope):
            output += "Code(\(quoted(code)), "
            write(.document(scope), into: &output, style: .compact, level: level)
            output += ")"
        default:
            output += scalar(value)
        }
    }

    private static func writeContainer(
        _ items: [(String?, BSONValue)], open: String, close: String, into output: inout String, style: Style,
        level: Int, budget: Int
    ) {
        guard !items.isEmpty else {
            output += open + close
            return
        }
        switch style {
        case .compact:
            output += open + " "
            for (index, (key, value)) in items.enumerated() {
                if output.utf8.count > budget { return }
                if index > 0 { output += ", " }
                if let key { output += key + ": " }
                write(value, into: &output, style: style, level: level + 1, budget: budget)
                if output.utf8.count > budget { return }  // cut short: what's written is the start of the whole
            }
            output += " " + close
        case .pretty(let indent):
            let inner = String(repeating: " ", count: indent * (level + 1))
            output += open + "\n"
            for (index, (key, value)) in items.enumerated() {
                if output.utf8.count > budget { return }
                output += inner
                if let key { output += key + ": " }
                write(value, into: &output, style: style, level: level + 1, budget: budget)
                if output.utf8.count > budget { return }
                output += index < items.count - 1 ? ",\n" : "\n"
            }
            output += String(repeating: " ", count: indent * level) + close
        }
    }

    static func scalar(_ value: BSONValue) -> String {
        switch value {
        case .double(let d): return double(d)
        case .string(let s): return quoted(s)
        case .binary(let b):
            if b.subtype == BSONBinary.uuid, b.data.count == 16 { return "UUID(\"\(uuidString(b.data))\")" }
            return "BinData(\(b.subtype), \"\(Data(b.data).base64EncodedString())\")"
        case .undefined: return "undefined"
        case .objectId(let id): return "ObjectId(\"\(id.hex)\")"
        case .bool(let b): return b ? "true" : "false"
        case .date(let ms): return date(ms)
        case .null: return "null"
        case .regex(let r): return "RegExp(\(quoted(r.pattern)), \(quoted(r.options)))"
        case .dbPointer(let namespace, let id): return "DBPointer(\(quoted(namespace)), ObjectId(\"\(id.hex)\"))"
        case .code(let c): return "Code(\(quoted(c)))"
        // mongosh has no Symbol constructor; the Extended JSON wrapper parses back as a symbol, not a string.
        case .symbol(let s): return "{ $symbol: \(quoted(s)) }"
        case .int32(let i): return String(i)
        case .timestamp(let ts): return "Timestamp({ t: \(ts.t), i: \(ts.i) })"
        case .int64(let i): return "NumberLong(\"\(i)\")"
        case .decimal128(let d): return "NumberDecimal(\"\(d)\")"
        case .minKey: return "MinKey()"
        case .maxKey: return "MaxKey()"
        case .document, .array, .codeWithScope: return render(value)
        }
    }

    static func double(_ d: Double) -> String {
        if d.isNaN { return "NaN" }
        if d.isInfinite { return d < 0 ? "-Infinity" : "Infinity" }
        if d == 0, d.sign == .minus { return "Double(-0)" }
        // Integral doubles need an explicit constructor or they'd come back as int32.
        if d == d.rounded(), abs(d) < 1e16 { return "Double(\(Int64(d)))" }
        return "\(d)"
    }

    /// `ISODate("…")` for dates the ISO formatter can represent, `new Date(ms)` otherwise.
    static func date(_ ms: Int64) -> String {
        // Years 0000–9999 only; outside that ISO 8601 strings aren't portable.
        guard ms >= -62_167_219_200_000, ms <= 253_402_300_799_999 else { return "new Date(\(ms))" }
        return "ISODate(\"\(isoString(ms))\")"
    }

    /// `2026-09-28T12:34:56.789Z` (always UTC, always milliseconds; years before 0 as `-0001`). Pure arithmetic — no
    /// Calendar, no allocation beyond the string — because grids format thousands of dates per page.
    public static func isoString(_ ms: Int64) -> String {
        let (days, msOfDay) = ms.floorDivided(by: 86_400_000)
        let (year, month, day) = civil(fromDays: days)
        let h = msOfDay / 3_600_000
        let m = msOfDay / 60_000 % 60
        let s = msOfDay / 1000 % 60
        let f = msOfDay % 1000
        func pad(_ v: Int64, _ width: Int) -> String {
            let digits = String(v.magnitude)
            let padded = String(repeating: "0", count: max(0, width - digits.count)) + digits
            return v < 0 ? "-" + padded : padded
        }
        return "\(pad(year, 4))-\(pad(month, 2))-\(pad(day, 2))T\(pad(h, 2)):\(pad(m, 2)):\(pad(s, 2)).\(pad(f, 3))Z"
    }

    /// Howard Hinnant's days-from-civil inverse (proleptic Gregorian calendar).
    static func civil(fromDays days: Int64) -> (year: Int64, month: Int64, day: Int64) {
        let z = days + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let day = doy - (153 * mp + 2) / 5 + 1
        let month = mp < 10 ? mp + 3 : mp - 9
        return (yoe + era * 400 + (month <= 2 ? 1 : 0), month, day)
    }

    static func uuidString(_ bytes: [UInt8]) -> String {
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        let parts = [
            hex.prefix(8), hex.dropFirst(8).prefix(4), hex.dropFirst(12).prefix(4),
            hex.dropFirst(16).prefix(4), hex.dropFirst(20),
        ]
        return parts.joined(separator: "-")
    }

    /// Keys stay bare when they're valid JS identifiers; everything else is quoted.
    static func key(_ key: String) -> String {
        guard let first = key.unicodeScalars.first,
            first == "_" || first == "$" || CharacterSet.letters.contains(first),
            key.unicodeScalars.allSatisfy({ $0 == "_" || $0 == "$" || CharacterSet.alphanumerics.contains($0) }),
            key.unicodeScalars.allSatisfy(\.isASCII)
        else { return quoted(key) }
        return key
    }

    /// A double-quoted JS string literal with JSON-style escapes.
    public static func quoted(_ string: String) -> String {
        var result = "\""
        for scalar in string.unicodeScalars {
            switch scalar {
            case "\"": result += "\\\""
            case "\\": result += "\\\\"
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            case "\u{2028}": result += "\\u2028"
            case "\u{2029}": result += "\\u2029"
            default:
                if scalar.value < 0x20 {
                    result += String(format: "\\u%04x", scalar.value)
                } else {
                    result.unicodeScalars.append(scalar)
                }
            }
        }
        return result + "\""
    }
}

extension Int64 {
    /// Floor division with a non-negative remainder (for dates before 1970).
    func floorDivided(by divisor: Int64) -> (quotient: Int64, remainder: Int64) {
        let q = self / divisor
        let r = self % divisor
        return r < 0 ? (q - 1, r + divisor) : (q, r)
    }
}
