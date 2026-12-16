import Foundation

/// One-line, length-capped previews of BSON values for grid cells, tree rows and tooltips.
///
/// Previews are for reading, not round-tripping (use `ShellSyntax` or EJSON for that). They are
/// computed off the main actor per page, so they must stay cheap: containers summarize instead of
/// rendering their contents.
public enum DisplayFormatter {
    public static let defaultMaxLength = 256

    public static func preview(_ value: BSONValue, maxLength: Int = defaultMaxLength) -> String {
        truncate(raw(value, maxLength: maxLength), to: maxLength)
    }

    /// Strings are cut *before* any processing, so a 10 MB value costs the same as a short one. The cut counts
    /// Unicode scalars, not Characters: one "Character" can be megabytes of combining marks.
    static func raw(_ value: BSONValue, maxLength: Int) -> String {
        func head(_ s: String) -> String { sanitized(s, maxScalars: maxLength * 2 + 1) }
        return switch value {
        case .string(let s), .symbol(let s): head(s)
        case .code(let c): head(c)
        case .codeWithScope(let c, _): head(c)
        case .document(let doc):
            doc.isEmpty ? "{}" : "{ \(fieldCount(doc.count)) }"
        case .array(let doc):
            // Empty reads like `{}` (QA F-M5-12: "[0]").
            doc.isEmpty ? "[]" : "[\(doc.count)]"
        case .double(let d): d.isNaN ? "NaN" : d.isInfinite ? (d < 0 ? "-Infinity" : "Infinity") : "\(d)"
        case .int32(let i): String(i)
        case .int64(let i): String(i)
        case .decimal128(let d): d.description
        case .date(let ms): ShellSyntax.isoString(ms)
        case .objectId(let id): id.hex
        case .bool(let b): b ? "true" : "false"
        case .null: "null"
        case .undefined: "undefined"
        case .binary(let b):
            b.subtype == BSONBinary.uuid && b.data.count == 16
                ? ShellSyntax.uuidString(b.data)
                : String(
                    localized: "displayFormatter.binary",
                    defaultValue: "Binary(\(String(b.subtype))) · \(b.data.count) bytes")
        case .regex(let r): "/\(head(r.pattern))/\(head(r.options))"
        case .timestamp(let ts): "Timestamp(\(ts.t), \(ts.i))"
        case .dbPointer(let ns, let id): "\(ns) · \(id.hex)"
        case .minKey: "MinKey"
        case .maxKey: "MaxKey"
        }
    }

    /// Text from documents (values and keys) as it's safe to show: line breaks as ⏎, and control, bidirectional
    /// and invisible characters as a visible `‹U+202E›` so they can't reorder or hide what's around them. At most
    /// `maxScalars` scalars are looked at. Display only: copies and exports keep the exact data.
    public static func sanitized(_ text: String, maxScalars: Int = defaultMaxLength * 2 + 1) -> String {
        var result = String.UnicodeScalarView()
        var previousWasCR = false
        for scalar in text.unicodeScalars.prefix(maxScalars) {
            defer { previousWasCR = scalar == "\r" }
            switch scalar.value {
            case 0x0A where previousWasCR:
                continue  // CRLF is one break
            case 0x0A, 0x0D, 0x85, 0x2028, 0x2029:
                result.append("⏎")
            case 0x09:
                result.append(" ")
            case 0x00...0x1F, 0x7F...0x9F, 0x061C, 0x200B, 0x200E, 0x200F, 0x202A...0x202E, 0x2060...0x2064,
                0x2066...0x2069, 0xFEFF:
                result.append(contentsOf: "‹U+\(String(scalar.value, radix: 16, uppercase: true))›".unicodeScalars)
            default:
                result.append(scalar)
            }
        }
        return String(result)
    }

    /// A key for column titles and tree rows: sanitized and length-capped like a value. The empty name shows as `""`,
    /// not as nothing (QA F-M5-11).
    public static func key(_ key: String, maxLength: Int = defaultMaxLength) -> String {
        guard !key.isEmpty else { return "\"\"" }
        return truncate(sanitized(key, maxScalars: maxLength * 2 + 1), to: maxLength)
    }

    static func fieldCount(_ count: Int) -> String {
        String(
            AttributedString(localized: "displayFormatter.fieldCount", defaultValue: "^[\(count) field](inflect: true)")
                .characters)
    }

    /// Cuts at a character boundary and appends "…" when longer than `maxLength` characters.
    public static func truncate(_ string: String, to maxLength: Int) -> String {
        guard maxLength > 0 else { return "" }
        let head = string.prefix(maxLength)
        guard head.endIndex < string.endIndex else { return string }
        return String(head.dropLast()) + "…"
    }
}
