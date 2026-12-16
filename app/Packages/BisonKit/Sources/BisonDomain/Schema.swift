import BSONCore

/// A BSON type as the schema view and autocomplete name it (SCH-01).
public enum FieldType: String, Sendable, Hashable, CaseIterable {
    case double, string, document, array, binary, undefined, objectId, bool, date, null, regex, dbPointer
    case javascript, symbol, javascriptWithScope, int32, timestamp, int64, decimal, minKey, maxKey

    public init(_ value: BSONValue) {
        self =
            switch value {
            case .double: .double
            case .string: .string
            case .document: .document
            case .array: .array
            case .binary: .binary
            case .undefined: .undefined
            case .objectId: .objectId
            case .bool: .bool
            case .date: .date
            case .null: .null
            case .regex: .regex
            case .dbPointer: .dbPointer
            case .code: .javascript
            case .symbol: .symbol
            case .codeWithScope: .javascriptWithScope
            case .int32: .int32
            case .timestamp: .timestamp
            case .int64: .int64
            case .decimal128: .decimal
            case .minKey: .minKey
            case .maxKey: .maxKey
            }
    }

    /// The alias `$type` accepts for this type (e.g. "int", "long", "object", "binData").
    public var queryAlias: String {
        switch self {
        case .document: "object"
        case .binary: "binData"
        case .int32: "int"
        case .int64: "long"
        default: rawValue
        }
    }
}

/// How often a type occurs at one field path.
public struct TypeFrequency: Sendable, Hashable {
    public var type: FieldType
    public var count: Int
    /// `count` as a fraction (0…1) of all values observed at the path.
    public var fraction: Double

    public init(type: FieldType, count: Int, fraction: Double) {
        self.type = type
        self.count = count
        self.fraction = fraction
    }
}

/// What the sample says about one field path (SCH-01).
///
/// **Path convention.** Paths are MongoDB dotted paths, exactly as a query would address them: a
/// sub-document field is `address.city`, and fields of documents *inside arrays* reuse the array's path
/// (`items.sku` for `items: [{ sku: … }]`), because `{ "items.sku": … }` is how a query reaches them. An
/// array field records `array` in `types`, and the types of its elements (flattened through nested
/// arrays) in `arrayElementTypes`; scalar elements also feed `examples` and `enumValues`, since a query
/// on an array field matches its elements.
public struct FieldSchema: Sendable, Hashable {
    /// Dotted path (`address.city`).
    public var path: String
    /// Path components; exact even when a key itself contains a dot.
    public var components: [String]
    /// Sampled documents that contain the path at least once.
    public var documentCount: Int
    /// `documentCount` as a fraction (0…1) of the sample.
    public var presence: Double
    /// Values seen at the path, most frequent first (ties: first seen). One per occurrence, so a path inside
    /// an array of documents can have more values than documents.
    public var types: [TypeFrequency]
    /// For array values: the types of their elements, most frequent first.
    public var arrayElementTypes: [TypeFrequency]
    /// Up to `SchemaInference.Options.maxExamples` distinct scalar values, in first-seen order.
    public var examples: [BSONValue]
    /// The distinct values when the path looks like an enum (see `SchemaInference`), most frequent
    /// first; nil otherwise.
    public var enumValues: [BSONValue]?

    public init(
        path: String, components: [String], documentCount: Int, presence: Double, types: [TypeFrequency],
        arrayElementTypes: [TypeFrequency] = [], examples: [BSONValue] = [], enumValues: [BSONValue]? = nil
    ) {
        self.path = path
        self.components = components
        self.documentCount = documentCount
        self.presence = presence
        self.types = types
        self.arrayElementTypes = arrayElementTypes
        self.examples = examples
        self.enumValues = enumValues
    }

    /// The last path component.
    public var name: String { components.last ?? path }

    /// The most frequent type, or nil when nothing was seen.
    public var dominantType: FieldType? { types.first?.type }

    /// E.g. "string 80% · int32 20%"; arrays name their element types: "array 100% (string)". Type names
    /// are BSON identifiers and stay unlocalized.
    public var typeSummary: String {
        types.map { frequency in
            var part = "\(frequency.type.rawValue) \(Self.percent(frequency.fraction))"
            if frequency.type == .array, !arrayElementTypes.isEmpty {
                part += " (\(arrayElementTypes.map(\.type.rawValue).joined(separator: ", ")))"
            }
            return part
        }
        .joined(separator: " · ")
    }

    static func percent(_ fraction: Double) -> String {
        let rounded = Int((fraction * 100).rounded())
        if rounded == 0, fraction > 0 { return "<1%" }
        return "\(rounded)%"
    }
}

/// The inferred shape of a collection from a sample of its documents (SCH-01).
public struct CollectionSchema: Sendable, Hashable {
    /// Number of documents sampled.
    public var sampleSize: Int
    /// Every path, in first-seen order with `_id` (and its sub-paths) first.
    public var fields: [FieldSchema]
    /// True when inference stopped adding paths at `SchemaInference.Options.maxFields`.
    public var isTruncated: Bool
    private var index: [String: Int]

    public init(sampleSize: Int, fields: [FieldSchema], isTruncated: Bool = false) {
        self.sampleSize = sampleSize
        self.fields = fields
        self.isTruncated = isTruncated
        var index: [String: Int] = [:]
        for (offset, field) in fields.enumerated() where index[field.path] == nil { index[field.path] = offset }
        self.index = index
    }

    public static let empty = CollectionSchema(sampleSize: 0, fields: [])

    /// The field at a dotted path.
    public subscript(path: String) -> FieldSchema? {
        index[path].map { fields[$0] }
    }

    /// Fields strictly below `prefix` (all depths when `directOnly` is false), in schema order.
    public func descendants(of prefix: [String], directOnly: Bool = false) -> [FieldSchema] {
        fields.filter { field in
            field.components.count > prefix.count && field.components.starts(with: prefix)
                && (!directOnly || field.components.count == prefix.count + 1)
        }
    }
}
