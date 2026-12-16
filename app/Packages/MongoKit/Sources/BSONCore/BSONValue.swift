/// Binary data with its BSON subtype. For the old binary subtype 0x02 the inner length prefix is
/// handled by the codec; `data` is always just the payload.
public struct BSONBinary: Sendable, Hashable {
    public var subtype: UInt8
    public var data: [UInt8]

    public init(subtype: UInt8, data: [UInt8]) {
        self.subtype = subtype
        self.data = data
    }

    public static let generic: UInt8 = 0x00
    public static let function: UInt8 = 0x01
    public static let oldBinary: UInt8 = 0x02
    public static let uuidOld: UInt8 = 0x03
    public static let uuid: UInt8 = 0x04
    public static let md5: UInt8 = 0x05
    public static let encrypted: UInt8 = 0x06
    public static let column: UInt8 = 0x07
    public static let sensitive: UInt8 = 0x08
    public static let vector: UInt8 = 0x09
}

public struct BSONRegex: Sendable, Hashable {
    public var pattern: String
    /// Kept exactly as stored (not re-sorted), so round-trips are byte-exact. The shell parser validates and sorts
    /// the flags people type, as BSON requires.
    public var options: String

    public init(pattern: String, options: String) {
        self.pattern = pattern
        self.options = options
    }
}

/// A MongoDB internal timestamp: seconds since the epoch (`t`) and an ordinal (`i`).
public struct BSONTimestamp: Sendable, Hashable {
    public var t: UInt32
    public var i: UInt32

    public init(t: UInt32, i: UInt32) {
        self.t = t
        self.i = i
    }
}

/// One BSON value. Every type is preserved exactly — nothing is widened, narrowed or rounded.
public enum BSONValue: Sendable {
    case double(Double)
    case string(String)
    case document(BSONDocument)
    case array(BSONDocument)
    case binary(BSONBinary)
    case undefined
    case objectId(ObjectId)
    case bool(Bool)
    /// Milliseconds since the Unix epoch (may be negative or beyond `Date`'s comfortable range).
    case date(Int64)
    case null
    case regex(BSONRegex)
    case dbPointer(namespace: String, id: ObjectId)
    case code(String)
    case symbol(String)
    case codeWithScope(code: String, scope: BSONDocument)
    case int32(Int32)
    case timestamp(BSONTimestamp)
    case int64(Int64)
    case decimal128(Decimal128)
    case minKey
    case maxKey

    /// The BSON element type byte.
    public var typeByte: UInt8 {
        switch self {
        case .double: 0x01
        case .string: 0x02
        case .document: 0x03
        case .array: 0x04
        case .binary: 0x05
        case .undefined: 0x06
        case .objectId: 0x07
        case .bool: 0x08
        case .date: 0x09
        case .null: 0x0A
        case .regex: 0x0B
        case .dbPointer: 0x0C
        case .code: 0x0D
        case .symbol: 0x0E
        case .codeWithScope: 0x0F
        case .int32: 0x10
        case .timestamp: 0x11
        case .int64: 0x12
        case .decimal128: 0x13
        case .minKey: 0xFF
        case .maxKey: 0x7F
        }
    }

    /// The type's name as MongoDB/`$type` spells it (e.g. "objectId", "long", "decimal").
    public var typeName: String {
        switch self {
        case .double: "double"
        case .string: "string"
        case .document: "object"
        case .array: "array"
        case .binary: "binData"
        case .undefined: "undefined"
        case .objectId: "objectId"
        case .bool: "bool"
        case .date: "date"
        case .null: "null"
        case .regex: "regex"
        case .dbPointer: "dbPointer"
        case .code: "javascript"
        case .symbol: "symbol"
        case .codeWithScope: "javascriptWithScope"
        case .int32: "int"
        case .timestamp: "timestamp"
        case .int64: "long"
        case .decimal128: "decimal"
        case .minKey: "minKey"
        case .maxKey: "maxKey"
        }
    }

    /// The value's bytes as they appear after the type byte and key inside a document. (A regex with NUL in its
    /// pattern or options can't go into a document; its bytes here only serve equality and hashing.)
    public var encodedValue: [UInt8] {
        var writer = BSONWriter()
        writer.appendEncoding(of: self)
        return writer.bytes
    }
}

// Equality and hashing are by type and exact encoding: -0.0 ≠ 0.0, NaN == NaN with the same payload,
// Decimal128 1.0 ≠ 1.00 — matching how the server stores the value.
extension BSONValue: Hashable {
    public static func == (lhs: BSONValue, rhs: BSONValue) -> Bool {
        lhs.typeByte == rhs.typeByte && lhs.encodedValue == rhs.encodedValue
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(typeByte)
        hasher.combine(encodedValue)
    }
}

extension BSONValue: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral,
    ExpressibleByBooleanLiteral, ExpressibleByNilLiteral
{
    public init(stringLiteral value: String) { self = .string(value) }
    /// Integer literals become int32 when they fit, otherwise int64 — like the shell.
    public init(integerLiteral value: Int64) {
        self = Int32(exactly: value).map(BSONValue.int32) ?? .int64(value)
    }
    public init(floatLiteral value: Double) { self = .double(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(nilLiteral: ()) { self = .null }
}

/// `["a": ["b": 1]]` builds nested documents directly (commands and tests read naturally).
extension BSONValue: ExpressibleByDictionaryLiteral {
    public init(dictionaryLiteral elements: (String, BSONValue)...) {
        do {
            self = .document(try BSONDocument(elements))
        } catch {
            preconditionFailure("invalid BSON document literal: \(error)")
        }
    }
}
