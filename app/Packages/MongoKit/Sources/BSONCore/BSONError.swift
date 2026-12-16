/// Why a byte sequence isn't valid BSON, or why a value can't be converted.
public enum BSONError: Error, Sendable, Hashable, CustomStringConvertible {
    /// The bytes end before a length-prefixed or fixed-size value is complete.
    case truncated(offset: Int)
    /// A declared length disagrees with the data (document, string, binary, code-with-scope…).
    case invalidLength(offset: Int)
    /// A document or C string is missing its trailing 0x00.
    case missingTerminator(offset: Int)
    /// An element type byte that BSON doesn't define.
    case unknownType(UInt8, offset: Int)
    /// A string or key that isn't valid UTF-8.
    case invalidUTF8(offset: Int)
    /// A boolean byte other than 0 or 1.
    case invalidBoolean(offset: Int)
    /// A value that can't be represented (e.g. an out-of-range Decimal128 string).
    case invalidValue(String)

    public var description: String {
        switch self {
        case .truncated(let offset): "BSON is truncated at byte \(offset)"
        case .invalidLength(let offset): "Invalid length at byte \(offset)"
        case .missingTerminator(let offset): "Missing terminator at byte \(offset)"
        case .unknownType(let type, let offset): "Unknown BSON type 0x\(String(type, radix: 16)) at byte \(offset)"
        case .invalidUTF8(let offset): "Invalid UTF-8 at byte \(offset)"
        case .invalidBoolean(let offset): "Invalid boolean at byte \(offset)"
        case .invalidValue(let reason): reason
        }
    }
}
