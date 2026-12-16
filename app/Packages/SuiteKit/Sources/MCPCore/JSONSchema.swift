import Foundation
import MCPWire

/// The subset of JSON Schema that tool arguments and results need, with a validator.
///
/// Supported keywords: `type` (one or several), `properties`, `required`, `additionalProperties`
/// (boolean), `items`, `enum`, `minimum`/`maximum`, `minLength`/`maxLength` and
/// `minItems`/`maxItems`. Anything in `extra` (for example `format` or `default`) is published to
/// clients but not enforced.
public struct JSONSchema: Sendable, Hashable {
    /// A JSON Schema primitive type.
    public enum ValueType: String, Sendable, Hashable, CaseIterable {
        case object, array, string, integer, number, boolean, null
    }

    /// Allowed types; empty means any type.
    public var types: Set<ValueType>
    public var description: String?
    public var properties: [String: JSONSchema]
    public var required: [String]
    /// `false` rejects keys not listed in `properties`; `nil` or `true` allows them.
    public var additionalProperties: Bool?
    public var enumValues: [JSONValue]?
    public var minimum: Double?
    public var maximum: Double?
    public var minLength: Int?
    public var maxLength: Int?
    public var minItems: Int?
    public var maxItems: Int?
    /// Extra keywords published verbatim and not validated.
    public var extra: [String: JSONValue]
    // Arrays give the recursive `items` schema the indirection a struct needs.
    private var itemStorage: [JSONSchema]

    /// Schema of array elements.
    public var items: JSONSchema? {
        get { itemStorage.first }
        set { itemStorage = newValue.map { [$0] } ?? [] }
    }

    public init(
        types: Set<ValueType> = [], description: String? = nil, properties: [String: JSONSchema] = [:],
        required: [String] = [], additionalProperties: Bool? = nil, items: JSONSchema? = nil,
        enumValues: [JSONValue]? = nil, minimum: Double? = nil, maximum: Double? = nil, minLength: Int? = nil,
        maxLength: Int? = nil, minItems: Int? = nil, maxItems: Int? = nil, extra: [String: JSONValue] = [:]
    ) {
        self.types = types
        self.description = description
        self.properties = properties
        self.required = required
        self.additionalProperties = additionalProperties
        self.itemStorage = items.map { [$0] } ?? []
        self.enumValues = enumValues
        self.minimum = minimum
        self.maximum = maximum
        self.minLength = minLength
        self.maxLength = maxLength
        self.minItems = minItems
        self.maxItems = maxItems
        self.extra = extra
    }

    /// An object schema. Tool input schemas default to rejecting unknown keys.
    public static func object(
        _ properties: [String: JSONSchema] = [:], required: [String] = [], additionalProperties: Bool? = false,
        description: String? = nil
    ) -> JSONSchema {
        JSONSchema(
            types: [.object], description: description, properties: properties, required: required,
            additionalProperties: additionalProperties)
    }

    /// A string schema, optionally limited to `enum` values and a length range.
    public static func string(
        description: String? = nil, enum values: [String]? = nil, minLength: Int? = nil, maxLength: Int? = nil
    ) -> JSONSchema {
        JSONSchema(
            types: [.string], description: description, enumValues: values?.map(JSONValue.string),
            minLength: minLength, maxLength: maxLength)
    }

    /// An integer schema with an optional inclusive range.
    public static func integer(description: String? = nil, minimum: Int64? = nil, maximum: Int64? = nil) -> JSONSchema {
        JSONSchema(
            types: [.integer], description: description, minimum: minimum.map(Double.init),
            maximum: maximum.map(Double.init))
    }

    /// A number schema (integers accepted) with an optional inclusive range.
    public static func number(description: String? = nil, minimum: Double? = nil, maximum: Double? = nil) -> JSONSchema
    {
        JSONSchema(types: [.number], description: description, minimum: minimum, maximum: maximum)
    }

    /// A boolean schema.
    public static func boolean(description: String? = nil) -> JSONSchema {
        JSONSchema(types: [.boolean], description: description)
    }

    /// An array schema, optionally typing its items and bounding its length.
    public static func array(
        of items: JSONSchema? = nil, description: String? = nil, minItems: Int? = nil, maxItems: Int? = nil
    ) -> JSONSchema {
        JSONSchema(types: [.array], description: description, items: items, minItems: minItems, maxItems: maxItems)
    }

    /// Accepts any JSON value (for EJSON documents and pipelines that the tool parses itself).
    public static func any(description: String? = nil) -> JSONSchema {
        JSONSchema(description: description)
    }

    /// The schema as JSON, for `tools/list`.
    public var jsonValue: JSONValue {
        var object = extra
        if types.count == 1, let type = types.first {
            object["type"] = .string(type.rawValue)
        } else if !types.isEmpty {
            object["type"] = .array(types.map(\.rawValue).sorted().map(JSONValue.string))
        }
        if let description { object["description"] = .string(description) }
        if !properties.isEmpty || types == [.object] {
            object["properties"] = .object(properties.mapValues(\.jsonValue))
        }
        if !required.isEmpty { object["required"] = .array(required.map(JSONValue.string)) }
        if let additionalProperties { object["additionalProperties"] = .bool(additionalProperties) }
        if let items { object["items"] = items.jsonValue }
        if let enumValues { object["enum"] = .array(enumValues) }
        if let minimum { object["minimum"] = Self.number(minimum) }
        if let maximum { object["maximum"] = Self.number(maximum) }
        if let minLength { object["minLength"] = .int(Int64(minLength)) }
        if let maxLength { object["maxLength"] = .int(Int64(maxLength)) }
        if let minItems { object["minItems"] = .int(Int64(minItems)) }
        if let maxItems { object["maxItems"] = .int(Int64(maxItems)) }
        return .object(object)
    }

    private static func number(_ value: Double) -> JSONValue {
        if value == value.rounded(), abs(value) < 9e15 { return .int(Int64(value)) }
        return .double(value)
    }
}

/// One way an argument fails its schema.
public struct SchemaViolation: Sendable, Hashable, CustomStringConvertible {
    /// Dotted path to the offending value (`find.limit`, `documents[2]`); empty for the root.
    public var path: String
    public var message: String

    public init(path: String, message: String) {
        self.path = path
        self.message = message
    }

    public var description: String { path.isEmpty ? message : "`\(path)` \(message)" }
}

extension JSONSchema {
    /// Validates `value`, returning every violation found (at most `limit`), in a stable order.
    public func validate(_ value: JSONValue, limit: Int = 20) -> [SchemaViolation] {
        var violations: [SchemaViolation] = []
        check(value, path: "", into: &violations, limit: limit)
        return violations
    }

    private func check(_ value: JSONValue, path: String, into violations: inout [SchemaViolation], limit: Int) {
        guard violations.count < limit else { return }
        func fail(_ message: String) { violations.append(SchemaViolation(path: path, message: message)) }

        if !types.isEmpty, !types.contains(where: { Self.matches(value, $0) }) {
            let expected = types.map(\.rawValue).sorted().joined(separator: " or ")
            fail("must be \(Self.article(expected)) \(expected), not \(value.typeName)")
            return
        }
        if let enumValues, !enumValues.contains(value) {
            let allowed = enumValues.map(\.jsonText).joined(separator: ", ")
            fail("must be one of: \(allowed)")
            return
        }
        switch value {
        case .int, .double:
            if let number = value.doubleValue {
                if let minimum, number < minimum { fail("must be at least \(Self.number(minimum).jsonText)") }
                if let maximum, number > maximum { fail("must be at most \(Self.number(maximum).jsonText)") }
            }
        case .string(let string):
            let length = string.count
            if let minLength, length < minLength { fail("must have at least \(minLength) characters") }
            if let maxLength, length > maxLength { fail("must have at most \(maxLength) characters") }
        case .array(let array):
            if let minItems, array.count < minItems { fail("must have at least \(minItems) items") }
            if let maxItems, array.count > maxItems { fail("must have at most \(maxItems) items") }
            if let items {
                for (index, element) in array.enumerated() {
                    items.check(element, path: "\(path)[\(index)]", into: &violations, limit: limit)
                }
            }
        case .object(let object):
            checkObject(object, path: path, into: &violations, limit: limit)
        case .null, .bool:
            break
        }
    }

    private func checkObject(
        _ object: [String: JSONValue], path: String, into violations: inout [SchemaViolation], limit: Int
    ) {
        func child(_ key: String) -> String { path.isEmpty ? key : "\(path).\(key)" }
        for key in required where object[key] == nil {
            guard violations.count < limit else { return }
            violations.append(SchemaViolation(path: child(key), message: "is required"))
        }
        for key in object.keys.sorted() {
            guard violations.count < limit, let value = object[key] else { return }
            if let schema = properties[key] {
                schema.check(value, path: child(key), into: &violations, limit: limit)
            } else if additionalProperties == false {
                violations.append(SchemaViolation(path: child(key), message: "is not a recognised argument"))
            }
        }
    }

    private static func matches(_ value: JSONValue, _ type: ValueType) -> Bool {
        switch (type, value) {
        case (.object, .object), (.array, .array), (.string, .string), (.boolean, .bool), (.null, .null),
            (.integer, .int), (.number, .int), (.number, .double):
            true
        case (.integer, .double(let double)):
            double == double.rounded() && double.isFinite
        default:
            false
        }
    }

    private static func article(_ word: String) -> String {
        word.first.map { "aeiou".contains($0) } == true ? "an" : "a"
    }
}
