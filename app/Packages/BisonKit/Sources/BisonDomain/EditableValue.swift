import BSONCore
import Foundation

/// The types offered in the editor's type menu (EDT-01). `other` covers values Bison shows but doesn't
/// edit (JavaScript code, symbols, DBPointers, `undefined`); they stay byte-exact unless replaced.
public enum BSONEditType: String, Sendable, Hashable, CaseIterable {
    case string, int32, int64, double, decimal128, bool, date, objectId, null, object, array, binary, uuid
    case timestamp, regex, minKey, maxKey
    /// JavaScript code, edited as its source text. Not in the type menu: values keep it, nothing converts to it.
    case javascript
    /// Undefined, DBPointer, Symbol and JavaScript with scope: shown, never edited as text.
    case other

    public init(of value: BSONValue) {
        self =
            switch value {
            case .string: .string
            case .int32: .int32
            case .int64: .int64
            case .double: .double
            case .decimal128: .decimal128
            case .bool: .bool
            case .date: .date
            case .objectId: .objectId
            case .null: .null
            case .document: .object
            case .array: .array
            case .binary(let binary): binary.subtype == BSONBinary.uuid && binary.data.count == 16 ? .uuid : .binary
            case .timestamp: .timestamp
            case .regex: .regex
            case .minKey: .minKey
            case .maxKey: .maxKey
            case .code: .javascript
            case .undefined, .dbPointer, .symbol, .codeWithScope: .other
            }
    }

    /// The types a user can pick in the type menu, in menu order.
    public static let menuTypes: [BSONEditType] = allCases.filter { $0 != .other && $0 != .javascript }

    public var displayName: String {
        switch self {
        case .string: String(localized: "editableValue.string", defaultValue: "String")
        case .int32: String(localized: "editableValue.int32", defaultValue: "Int32")
        case .int64: String(localized: "editableValue.int64", defaultValue: "Int64")
        case .double: String(localized: "editableValue.double", defaultValue: "Double")
        case .decimal128: String(localized: "editableValue.decimal128", defaultValue: "Decimal128")
        case .bool: String(localized: "editableValue.boolean", defaultValue: "Boolean")
        case .date: String(localized: "editableValue.date", defaultValue: "Date")
        case .objectId: String(localized: "editableValue.objectid", defaultValue: "ObjectId")
        case .null: String(localized: "editableValue.null", defaultValue: "Null")
        case .object: String(localized: "editableValue.object", defaultValue: "Object")
        case .array: String(localized: "editableValue.array", defaultValue: "Array")
        case .binary: String(localized: "editableValue.binary", defaultValue: "Binary")
        case .uuid: String(localized: "editableValue.uuid", defaultValue: "UUID")
        case .timestamp: String(localized: "editableValue.timestamp", defaultValue: "Timestamp")
        case .regex: String(localized: "editableValue.regex", defaultValue: "Regex")
        case .minKey: String(localized: "editableValue.minkey", defaultValue: "MinKey")
        case .maxKey: String(localized: "editableValue.maxkey", defaultValue: "MaxKey")
        case .javascript: String(localized: "editableValue.javascript", defaultValue: "JavaScript")
        case .other: String(localized: "editableValue.other", defaultValue: "Other")
        }
    }

    /// Whether values of this type are edited as text (inline in the grid, EDT-04, or in the tree).
    public var isTextEditable: Bool {
        switch self {
        case .null, .object, .array, .minKey, .maxKey, .other: false
        default: true
        }
    }

    /// Whether the value is a container shown as child rows in the tree.
    public var isContainer: Bool { self == .object || self == .array }
}

/// A validation or conversion failure, with a message and recovery suggestion for inline display.
public enum EditError: Error, Sendable, Hashable {
    case invalidInteger(BSONEditType)
    case outOfRange(BSONEditType)
    case invalidDouble
    case invalidDecimal
    case invalidBoolean
    case invalidDate
    case invalidObjectId
    case invalidBase64
    case invalidUUID
    case invalidTimestamp
    case invalidRegex
    /// BSON stores a regex as C strings, so a NUL would end the pattern early and corrupt the document.
    case regexContainsNUL
    /// Object/array text that isn't valid mongosh syntax; carries the parser's message.
    case invalidSyntax(String)
    /// The conversion would round or drop information.
    case inexact(from: BSONEditType, to: BSONEditType)
    case notConvertible(from: BSONEditType, to: BSONEditType)
    case readOnly(BSONEditType)
    case emptyKey
    case keyContainsNUL
    case duplicateKey(String)
    /// The top-level `_id` can't be renamed, retyped, edited or deleted when updating a document.
    case identifierLocked
    /// The node doesn't exist, or the operation doesn't apply to it (e.g. renaming an array element).
    case invalidOperation

    public var message: String {
        switch self {
        case .invalidInteger(let type):
            String(
                localized: "editableValue.needsAWholeNumber", defaultValue: "\(type.displayName) needs a whole number.")
        case .outOfRange(.int32):
            String(
                localized: "editableValue.int32ValuesRangeFrom",
                defaultValue: "Int32 values range from -2147483648 to 2147483647.")
        case .outOfRange(.int64):
            String(
                localized: "editableValue.int64ValuesRangeFrom",
                defaultValue: "Int64 values range from -9223372036854775808 to 9223372036854775807.")
        case .outOfRange(let type):
            String(
                localized: "editableValue.theValueIsOut",
                defaultValue: "The value is out of range for \(type.displayName).")
        case .invalidDouble:
            String(
                localized: "editableValue.enterANumberSuch",
                defaultValue: "Enter a number such as 3.14, -2e-7, NaN or Infinity.")
        case .invalidDecimal:
            String(
                localized: "editableValue.enterADecimalSuch",
                defaultValue: "Enter a decimal such as 1.10 or -3E+5 with at most 34 significant digits.")
        case .invalidBoolean: String(localized: "editableValue.enterTrueOrFalse", defaultValue: "Enter true or false.")
        case .invalidDate:
            String(
                localized: "editableValue.enterADateSuch",
                defaultValue: "Enter a date such as 2026-09-28, 2026-09-28T14:05:00.123Z or 2026-09-28 14:05+02:00.")
        case .invalidObjectId:
            String(
                localized: "editableValue.objectIdFormat",
                defaultValue: "An ObjectId is 24 hexadecimal characters (0–9, a–f).")
        case .invalidBase64:
            String(localized: "editableValue.enterTheBinaryData", defaultValue: "Enter the binary data as Base64.")
        case .invalidUUID:
            String(
                localized: "editableValue.uuidFormat",
                defaultValue: "A UUID is 32 hexadecimal digits, like 123e4567-e89b-12d3-a456-426614174000.")
        case .invalidTimestamp:
            String(
                localized: "editableValue.enterATimestampAs",
                defaultValue: "Enter a timestamp as seconds,increment, like 1700000000,1.")
        case .invalidRegex:
            String(
                localized: "editableValue.enterARegularExpression",
                defaultValue: "Enter a regular expression like /pattern/i. Allowed flags: i, l, m, s, u, x.")
        case .regexContainsNUL:
            String(
                localized: "editableValue.regularExpressionsCantContain",
                defaultValue: "Regular expressions can't contain a NUL character.")
        case .invalidSyntax(let detail):
            String(
                localized: "editableValue.thisIsntValidDocument",
                defaultValue: "This isn't valid document syntax: \(detail)")
        case .inexact(let from, let to):
            String(
                localized: "editableValue.thisValueCantBe",
                defaultValue: "This \(from.displayName) value can't be stored exactly as \(to.displayName).")
        case .notConvertible(let from, let to):
            String(
                localized: "editableValue.valuesCantBeConverted",
                defaultValue: "\(from.displayName) values can't be converted to \(to.displayName).")
        case .readOnly(let type):
            String(
                localized: "editableValue.valuesCantBeEdited",
                defaultValue: "\(type.displayName) values can't be edited here.")
        case .emptyKey: String(localized: "editableValue.fieldNamesCantBe", defaultValue: "Field names can't be empty.")
        case .keyContainsNUL:
            String(
                localized: "editableValue.fieldNamesCantContain",
                defaultValue: "Field names can't contain a NUL character.")
        case .duplicateKey(let key):
            String(
                localized: "editableValue.anotherFieldInThis",
                defaultValue: "Another field in this object is also named “\(key)”.")
        case .identifierLocked:
            String(localized: "editableValue.theIdFieldCant", defaultValue: "The _id field can't be changed.")
        case .invalidOperation:
            String(
                localized: "editableValue.thisChangeDoesntApply",
                defaultValue: "This change doesn't apply to the selected field.")
        }
    }

    public var recoverySuggestion: String? {
        switch self {
        case .inexact, .notConvertible:
            String(
                localized: "editableValue.chooseAnotherTypeOr",
                defaultValue: "Choose another type, or replace the value with an empty one of the new type.")
        case .duplicateKey: String(localized: "editableValue.renameOneOfThe", defaultValue: "Rename one of the fields.")
        case .identifierLocked:
            String(
                localized: "editableValue.duplicateTheDocumentTo",
                defaultValue: "Duplicate the document to save it with a different _id.")
        case .readOnly: String(localized: "editableValue.editItInThe", defaultValue: "Edit it in the raw EJSON editor.")
        default: nil
        }
    }
}

/// Typed text editing of single BSON values (EDT-01, EDT-04, EDT-08). Nothing goes through `Double` unless
/// the type *is* double: Int64 keeps every digit, Decimal128 keeps its exponent (`1.10` stays `1.10`) and
/// dates keep their milliseconds.
public enum EditableValue {
    // MARK: - Text

    /// The text a user edits for `value`. Round-trips through `parse(_:as:timeZone:binarySubtype:)` for
    /// every text-editable type. Dates are ISO-8601 with milliseconds in `timeZone` (`Z` when the offset is
    /// zero); dates outside years 0000–9999 are shown as epoch milliseconds.
    public static func editText(for value: BSONValue, timeZone: TimeZone = .gmt) -> String {
        switch value {
        case .string(let string): string
        case .int32(let int): String(int)
        case .int64(let int): String(int)
        case .double(let double): doubleText(double)
        case .decimal128(let decimal): decimal.description
        case .bool(let bool): bool ? "true" : "false"
        case .date(let ms): dateText(ms, timeZone: timeZone)
        case .objectId(let id): id.hex
        case .binary(let binary):
            BSONEditType(of: value) == .uuid ? uuidText(binary.data) : Data(binary.data).base64EncodedString()
        case .timestamp(let ts): "\(ts.t),\(ts.i)"
        case .regex(let regex): "/\(regex.pattern)/\(regex.options)"
        case .code(let code): code
        case .null: "null"
        case .minKey: "MinKey"
        case .maxKey: "MaxKey"
        default: ShellSyntax.render(value, style: .compact)
        }
    }

    /// Shortest text that parses back to the same bits: `1.0`, `0.1`, `1e-07`, `-0.0`, `NaN`, `-Infinity`.
    public static func doubleText(_ double: Double) -> String {
        if double.isNaN { return "NaN" }
        if double.isInfinite { return double < 0 ? "-Infinity" : "Infinity" }
        return "\(double)"
    }

    static func uuidText(_ bytes: [UInt8]) -> String {
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        return [
            hex.prefix(8), hex.dropFirst(8).prefix(4), hex.dropFirst(12).prefix(4), hex.dropFirst(16).prefix(4),
            hex.dropFirst(20),
        ].joined(separator: "-")
    }

    // MARK: - Parse

    /// Parses user text as `type`. Numbers and dates are validated strictly; nothing is rounded except a
    /// double's own binary rounding. `binarySubtype` is kept for `.binary` (pass the original's subtype).
    public static func parse(
        _ text: String, as type: BSONEditType, timeZone: TimeZone = .gmt, binarySubtype: UInt8 = BSONBinary.generic
    ) -> Result<BSONValue, EditError> {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch type {
        case .string: return .success(.string(text))
        case .int32: return parseInteger(trimmed, type: .int32).map { .int32(Int32(truncatingIfNeeded: $0)) }
        case .int64: return parseInteger(trimmed, type: .int64).map(BSONValue.int64)
        case .double: return parseDouble(trimmed).map(BSONValue.double)
        case .decimal128:
            guard let decimal = Decimal128(trimmed) else { return .failure(.invalidDecimal) }
            return .success(.decimal128(decimal))
        case .bool:
            switch trimmed.lowercased() {
            case "true": return .success(true)
            case "false": return .success(false)
            default: return .failure(.invalidBoolean)
            }
        case .date:
            guard let ms = DateText.parse(trimmed, timeZone: timeZone) else { return .failure(.invalidDate) }
            return .success(.date(ms))
        case .objectId:
            guard let id = ObjectId(hex: trimmed) else { return .failure(.invalidObjectId) }
            return .success(.objectId(id))
        case .binary:
            let compact = trimmed.filter { !$0.isWhitespace }
            guard let data = Data(base64Encoded: compact) else { return .failure(.invalidBase64) }
            return .success(.binary(BSONBinary(subtype: binarySubtype, data: Array(data))))
        case .uuid:
            guard let bytes = parseUUID(trimmed) else { return .failure(.invalidUUID) }
            return .success(.binary(BSONBinary(subtype: BSONBinary.uuid, data: bytes)))
        case .timestamp: return parseTimestamp(trimmed)
        case .regex: return parseRegex(text)
        case .null: return .success(.null)
        case .minKey: return .success(.minKey)
        case .maxKey: return .success(.maxKey)
        case .object, .array: return parseContainer(trimmed, as: type)
        case .javascript: return .success(.code(text))
        case .other: return .failure(.readOnly(.other))
        }
    }

    static func parseInteger(_ text: String, type: BSONEditType) -> Result<Int64, EditError> {
        let body = text.first == "+" || text.first == "-" ? text.dropFirst() : Substring(text)
        guard !body.isEmpty, body.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            return .failure(.invalidInteger(type))
        }
        guard let value = Int64(text.first == "+" ? String(body) : text) else { return .failure(.outOfRange(type)) }
        if type == .int32, Int32(exactly: value) == nil { return .failure(.outOfRange(type)) }
        return .success(value)
    }

    static func parseDouble(_ text: String) -> Result<Double, EditError> {
        let lower = text.lowercased()
        let unsigned = lower.first == "+" || lower.first == "-" ? String(lower.dropFirst()) : lower
        let negative = lower.first == "-"
        switch unsigned {
        case "nan": return .success(.nan)
        case "inf", "infinity": return .success(negative ? -.infinity : .infinity)
        default: break
        }
        let allowed = Set("0123456789.e+-")
        guard !unsigned.isEmpty, lower.allSatisfy({ allowed.contains($0) }), let double = Double(lower) else {
            return .failure(.invalidDouble)
        }
        guard double.isFinite else { return .failure(.outOfRange(.double)) }
        return .success(double)
    }

    static func parseUUID(_ text: String) -> [UInt8]? {
        let lower = text.lowercased()
        let hex: String
        if lower.count == 36 {
            let parts = lower.split(separator: "-", omittingEmptySubsequences: false)
            guard parts.map(\.count) == [8, 4, 4, 4, 12] else { return nil }
            hex = parts.joined()
        } else {
            hex = lower
        }
        guard hex.count == 32 else { return nil }
        var bytes: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return bytes
    }

    static func parseTimestamp(_ text: String) -> Result<BSONValue, EditError> {
        let parts = text.split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2, parts.allSatisfy({ $0.allSatisfy(\.isASCII) }), let t = UInt32(parts[0]),
            let i = UInt32(parts[1])
        else { return .failure(.invalidTimestamp) }
        return .success(.timestamp(BSONTimestamp(t: t, i: i)))
    }

    /// `/pattern/flags`; text that doesn't start with `/` is taken as a bare pattern with no flags. Flags are
    /// stored sorted, as the BSON spec requires.
    static func parseRegex(_ text: String) -> Result<BSONValue, EditError> {
        guard !text.utf8.contains(0) else { return .failure(.regexContainsNUL) }
        guard text.hasPrefix("/") else { return .success(.regex(BSONRegex(pattern: text, options: ""))) }
        guard let close = text.lastIndex(of: "/"), close > text.startIndex else { return .failure(.invalidRegex) }
        let pattern = String(text[text.index(after: text.startIndex)..<close])
        let flags = Array(text[text.index(after: close)...])
        guard flags.allSatisfy({ "ilmsux".contains($0) }), Set(flags).count == flags.count else {
            return .failure(.invalidRegex)
        }
        return .success(.regex(BSONRegex(pattern: pattern, options: String(flags.sorted()))))
    }

    static func parseContainer(_ text: String, as type: BSONEditType) -> Result<BSONValue, EditError> {
        do {
            let value = try ShellParser().parseValue(text)
            guard BSONEditType(of: value) == type else { return .failure(.invalidSyntax(type.displayName)) }
            return .success(value)
        } catch {
            return .failure(.invalidSyntax(error.description))
        }
    }

    // MARK: - Convert

    /// Converts a value for the type menu. Conversions are exact or fail with `.inexact` /
    /// `.notConvertible`; use `defaultValue(for:nowMillis:)` to replace the value instead. Null, MinKey,
    /// MaxKey and `undefined` convert to the new type's default value.
    public static func convert(
        _ value: BSONValue, to type: BSONEditType, nowMillis: Int64 = currentMillis()
    ) -> Result<BSONValue, EditError> {
        let source = BSONEditType(of: value)
        guard source != type else {
            return type == .other ? .failure(.readOnly(.other)) : .success(value)
        }
        switch type {
        case .null: return .success(.null)
        case .minKey: return .success(.minKey)
        case .maxKey: return .success(.maxKey)
        case .other: return .failure(.readOnly(.other))
        default: break
        }
        switch value {
        case .null, .minKey, .maxKey, .undefined: return .success(defaultValue(for: type, nowMillis: nowMillis))
        default: break
        }
        if type == .string { return .success(.string(stringForm(value))) }
        if case .string(let text) = value {
            return parse(text, as: type)
        }
        let failure = EditError.notConvertible(from: source, to: type)
        switch type {
        case .int32, .int64, .double, .decimal128, .bool, .date:
            return convertNumeric(value, source: source, to: type) ?? .failure(failure)
        case .object:
            guard case .array(let array) = value else { return .failure(failure) }
            return .success(.document(DocumentUpdate.document(array.map { ($0.key, $0.value) })))
        case .array:
            guard case .document(let document) = value else { return .success(.array(BSONDocument(array: [value]))) }
            // Only an object keyed "0", "1", … in order is an array already; any other names would be dropped.
            let isArrayShaped = document.keys.enumerated().allSatisfy {
                $0.element.utf8.elementsEqual(String($0.offset).utf8)
            }
            guard isArrayShaped else { return .failure(failure) }
            return .success(.array(BSONDocument(array: document.values)))
        case .uuid:
            guard case .binary(let binary) = value, binary.data.count == 16 else { return .failure(failure) }
            return .success(.binary(BSONBinary(subtype: BSONBinary.uuid, data: binary.data)))
        case .binary:
            guard case .binary(let binary) = value else { return .failure(failure) }
            return .success(.binary(BSONBinary(subtype: BSONBinary.generic, data: binary.data)))
        case .timestamp:
            guard case .date(let ms) = value else { return .failure(failure) }
            let (seconds, remainder) = ms.quotientAndRemainder(dividingBy: 1000)
            guard remainder == 0, let t = UInt32(exactly: seconds) else {
                return .failure(.inexact(from: .date, to: .timestamp))
            }
            return .success(.timestamp(BSONTimestamp(t: t, i: 0)))
        default:
            return .failure(failure)
        }
    }

    /// The value a new field of `type` starts with, and what "Replace with empty value" uses.
    public static func defaultValue(for type: BSONEditType, nowMillis: Int64 = currentMillis()) -> BSONValue {
        switch type {
        case .string: ""
        case .int32: .int32(0)
        case .int64: .int64(0)
        case .double: .double(0)
        // Decimal128 "0": coefficient 0, exponent 0 (biased 6176).
        case .decimal128: .decimal128(Decimal128(low: 0, high: 0x3040_0000_0000_0000))
        case .bool: false
        case .date: .date(nowMillis)
        case .objectId: .objectId(ObjectId.generate(at: Date(timeIntervalSince1970: TimeInterval(nowMillis / 1000))))
        case .object: .document(BSONDocument())
        case .array: .array(BSONDocument(array: []))
        case .binary: .binary(BSONBinary(subtype: BSONBinary.generic, data: []))
        case .uuid: .binary(BSONBinary(subtype: BSONBinary.uuid, data: withUnsafeBytes(of: UUID().uuid) { Array($0) }))
        case .timestamp: .timestamp(BSONTimestamp(t: 0, i: 0))
        case .regex: .regex(BSONRegex(pattern: "", options: ""))
        case .minKey: .minKey
        case .maxKey: .maxKey
        case .javascript: .code("")
        case .null, .other: .null
        }
    }

    public static func currentMillis() -> Int64 { millis(from: Date()) }

    /// Text for converting to String: code and symbols keep their source, everything else uses `editText`
    /// (dates in UTC).
    static func stringForm(_ value: BSONValue) -> String {
        switch value {
        case .code(let code), .symbol(let code), .codeWithScope(let code, _): code
        default: editText(for: value)
        }
    }

    /// Numeric-ish targets (int32, int64, double, decimal128, bool, date) from numbers, booleans, dates,
    /// ObjectIds and timestamps. Returns nil when the pair isn't convertible at all.
    static func convertNumeric(
        _ value: BSONValue, source: BSONEditType, to type: BSONEditType
    ) -> Result<BSONValue, EditError>? {
        let inexact = EditError.inexact(from: source, to: type)
        let decimal: ExactDecimal
        switch value {
        case .int32(let int): decimal = ExactDecimal(integer: Int64(int))
        case .int64(let int): decimal = ExactDecimal(integer: int)
        case .bool(let bool): decimal = ExactDecimal(integer: bool ? 1 : 0)
        case .date(let ms):
            guard type != .bool else { return nil }
            decimal = ExactDecimal(integer: ms)
        case .objectId(let id):
            guard type == .date else { return nil }
            return .success(.date(Int64(id.bytes[0..<4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }) * 1000))
        case .timestamp(let ts):
            guard type == .date else { return nil }
            return .success(.date(Int64(ts.t) * 1000))
        case .double(let double):
            if type == .decimal128 {
                return Decimal128(doubleText(double)).map { .success(.decimal128($0)) } ?? .failure(inexact)
            }
            guard let exact = ExactDecimal(doubleText(double)) else { return .failure(inexact) }
            decimal = exact
        case .decimal128(let value):
            if type == .double {
                let text = value.description
                if value.isNaN || value.isInfinite {
                    return parseDouble(text).mapError { _ in inexact }.map { .double($0) }
                }
                guard let double = Double(text), double.isFinite, ExactDecimal(doubleText(double)) == ExactDecimal(text)
                else { return .failure(inexact) }
                return .success(.double(double))
            }
            guard let exact = ExactDecimal(value.description) else { return .failure(inexact) }
            decimal = exact
        default:
            return nil
        }
        switch type {
        case .int32:
            guard let int = decimal.int64, let int32 = Int32(exactly: int) else { return .failure(inexact) }
            return .success(.int32(int32))
        case .int64:
            guard let int = decimal.int64 else { return .failure(inexact) }
            return .success(.int64(int))
        case .date:
            guard let int = decimal.int64 else { return .failure(inexact) }
            return .success(.date(int))
        case .bool:
            switch decimal.int64 {
            case 0: return .success(false)
            case 1: return .success(true)
            default: return .failure(inexact)
            }
        case .double:
            guard let int = decimal.int64, let double = Double(exactly: int) else { return .failure(inexact) }
            return .success(.double(double))
        default:  // .decimal128 from an integer
            guard let int = decimal.int64, let value = Decimal128(String(int)) else { return .failure(inexact) }
            return .success(.decimal128(value))
        }
    }

    // MARK: - Dates (EDT-08)

    /// A date shown both in UTC and in the user's time zone.
    public struct DateRenderings: Sendable, Hashable {
        public var utc: String
        public var local: String
        public var localTimeZone: TimeZone
    }

    public static func dateRenderings(_ ms: Int64, localTimeZone: TimeZone = .current) -> DateRenderings {
        DateRenderings(
            utc: dateText(ms, timeZone: .gmt), local: dateText(ms, timeZone: localTimeZone),
            localTimeZone: localTimeZone)
    }

    /// ISO-8601 with milliseconds in `timeZone`, e.g. `2026-09-28T14:05:00.123+02:00`.
    public static func dateText(_ ms: Int64, timeZone: TimeZone) -> String {
        DateText.format(ms, timeZone: timeZone)
    }

    /// Whether a date picker can show the date: years 0000–9999, the dates `editText` writes as ISO-8601. Others are
    /// edited as epoch milliseconds.
    public static func isPickable(_ ms: Int64) -> Bool { DateText.representable.contains(ms) }

    /// A `Date` for a date picker. Precise to well under a millisecond for years 0000–9999.
    public static func date(fromMillis ms: Int64) -> Date {
        Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
    }

    /// Epoch milliseconds for a date picked to the minute: a picker shows no seconds, so the original value's seconds
    /// and milliseconds are kept exactly, whatever seconds the picker's `Date` carries.
    public static func millis(fromPickedMinute date: Date, keepingSecondsOf original: Int64) -> Int64 {
        millis(from: date).floorDiv(60_000) * 60_000 + original.floorMod(60_000)
    }

    /// Epoch milliseconds for a picker's `Date`. Pickers work in whole seconds, so pass the original value to
    /// keep its milliseconds.
    public static func millis(from date: Date, preservingMillisecondsOf original: Int64? = nil) -> Int64 {
        let ms = Int64(exactly: (date.timeIntervalSince1970 * 1000).rounded()) ?? 0
        guard let original else { return ms }
        return ms.floorDiv(1000) * 1000 + original.floorMod(1000)
    }
}

/// A decimal number as sign, significant digits (no leading or trailing zeros) and exponent, for exact
/// comparisons between Int64, Double shortest text and Decimal128 text without floating point.
struct ExactDecimal: Hashable {
    var negative: Bool
    var digits: String
    var exponent: Int

    init(integer: Int64) {
        negative = integer < 0
        var digits = Substring(String(integer.magnitude))
        var exponent = 0
        while digits.last == "0" {
            digits = digits.dropLast()
            exponent += 1
        }
        self.digits = String(digits)
        self.exponent = digits.isEmpty ? 0 : exponent
    }

    /// Parses `[+-]digits[.digits][e[+-]digits]`.
    init?(_ text: String) {
        var rest = Substring(text.lowercased())
        negative = rest.first == "-"
        if rest.first == "-" || rest.first == "+" { rest = rest.dropFirst() }
        var exponent = 0
        if let e = rest.firstIndex(of: "e") {
            guard let value = Int(rest[rest.index(after: e)...]) else { return nil }
            exponent = value
            rest = rest[..<e]
        }
        let parts = rest.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count <= 2, parts.joined().allSatisfy({ $0.isASCII && $0.isNumber }), !parts.joined().isEmpty
        else { return nil }
        let fraction = parts.count == 2 ? parts[1] : ""
        var digits = Substring(parts[0] + fraction).drop { $0 == "0" }
        exponent -= fraction.count
        while digits.last == "0" {
            digits = digits.dropLast()
            exponent += 1
        }
        self.digits = String(digits)
        self.exponent = digits.isEmpty ? 0 : exponent
    }

    /// The exact Int64 value, or nil when fractional or out of range. Negative zero is 0.
    var int64: Int64? {
        guard !digits.isEmpty else { return 0 }
        guard exponent >= 0, digits.count + exponent <= 19 else { return nil }
        return Int64((negative ? "-" : "") + digits + String(repeating: "0", count: exponent))
    }
}

extension Int64 {
    func floorDiv(_ divisor: Int64) -> Int64 {
        let (q, r) = quotientAndRemainder(dividingBy: divisor)
        return r < 0 ? q - 1 : q
    }

    func floorMod(_ divisor: Int64) -> Int64 {
        let r = self % divisor
        return r < 0 ? r + divisor : r
    }
}

extension BSONEditType {
    /// The type a new-document template gives a sampled field: its most frequent type, and UUID for binary values
    /// that are all UUIDs (the schema counts every subtype as binary).
    public init(templateFor field: FieldSchema) {
        guard let type = field.dominantType else {
            self = .string
            return
        }
        let binaries = field.examples.filter { if case .binary = $0 { true } else { false } }
        if type == .binary, !binaries.isEmpty, binaries.allSatisfy({ BSONEditType(of: $0) == .uuid }) {
            self = .uuid
        } else {
            self.init(fieldType: type)
        }
    }

    /// The editing type for a sampled field type.
    public init(fieldType: FieldType) {
        self =
            switch fieldType {
            case .double: .double
            case .string, .symbol: .string
            case .document: .object
            case .array: .array
            case .binary: .binary
            case .objectId: .objectId
            case .bool: .bool
            case .date: .date
            case .null, .undefined: .null
            case .regex: .regex
            case .int32: .int32
            case .timestamp: .timestamp
            case .int64: .int64
            case .decimal: .decimal128
            case .minKey: .minKey
            case .maxKey: .maxKey
            case .javascript: .javascript
            case .dbPointer, .javascriptWithScope: .string
            }
    }
}
