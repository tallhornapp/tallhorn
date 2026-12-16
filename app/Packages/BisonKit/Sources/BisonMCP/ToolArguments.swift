import BSONCore
import BisonDomain
import BisonDriver
import Foundation
import MCPCore
import MCPWire

/// Typed access to a call's arguments. The schema already rejected unknown keys and wrong JSON
/// types; this layer turns filters, pipelines and documents into BSON through libbson's EJSON
/// parser (so Int64, Decimal128 and dates stay exact) and reports problems as `invalid_argument`.
///
/// JSON objects don't carry key order, and the transport parses arguments into unordered
/// dictionaries. Where order matters (`sort`, a multi-key `$sort` stage) agents pass an array of
/// single-key objects or an Extended JSON string instead; ambiguous objects are refused.
struct ToolArguments: Sendable {
    let raw: [String: JSONValue]

    init(_ raw: [String: JSONValue]) { self.raw = raw }

    /// A string argument, or nil when it's absent or not a string.
    subscript(key: String) -> String? { raw[key]?.stringValue }

    func has(_ key: String) -> Bool {
        if let value = raw[key], value != .null { return true }
        return false
    }

    func string(_ key: String) throws(ToolFailure) -> String {
        guard let value = raw[key]?.stringValue, !value.isEmpty else {
            throw invalid("`\(key)` is required.")
        }
        return value
    }

    func optionalString(_ key: String) -> String? {
        raw[key]?.stringValue
    }

    func int(_ key: String, default fallback: Int) -> Int {
        raw[key]?.intValue.map { Int(clamping: $0) } ?? fallback
    }

    func bool(_ key: String, default fallback: Bool) -> Bool {
        raw[key]?.boolValue ?? fallback
    }

    var connectionID: String {
        get throws(ToolFailure) { try string("connection") }
    }

    /// `database` + `collection`, validated as MongoDB names.
    func namespace() throws(ToolFailure) -> MongoNamespace {
        let database = try string("database")
        let collection = try string("collection")
        try Self.validateDatabaseName(database)
        try Self.validateCollectionName(collection)
        return MongoNamespace(database: database, collection: collection)
    }

    static func validateDatabaseName(_ name: String) throws(ToolFailure) {
        let forbidden = Set("/\\. \"$\0")
        guard !name.isEmpty, name.utf8.count < 64, !name.contains(where: forbidden.contains) else {
            throw invalid("`database` isn't a valid database name.")
        }
    }

    static func validateCollectionName(_ name: String) throws(ToolFailure) {
        guard !name.isEmpty, !name.hasPrefix("$"), !name.contains("\0"), name.utf8.count < 256 else {
            throw invalid("`collection` isn't a valid collection name.")
        }
    }

    /// An optional document argument (JSON object or Extended JSON string).
    func document(_ key: String) throws(ToolFailure) -> BSONDocument? {
        guard let value = raw[key], value != .null else { return nil }
        return try BSONArguments.document(value, argument: key)
    }

    /// An optional sort: `{field: 1}`, `[{a: 1}, {b: -1}]`, or an Extended JSON string.
    func sort(_ key: String) throws(ToolFailure) -> BSONDocument? {
        guard let value = raw[key], value != .null else { return nil }
        return try BSONArguments.sort(value, argument: key)
    }

    /// An optional pipeline: an array of stages (objects or EJSON strings) or one EJSON array string.
    func pipeline(_ key: String) throws(ToolFailure) -> [BSONDocument]? {
        guard let value = raw[key], value != .null else { return nil }
        return try BSONArguments.pipeline(value, argument: key)
    }

    /// One EJSON value (for example a document `_id`).
    func value(_ key: String) throws(ToolFailure) -> BSONValue {
        guard let value = raw[key], value != .null else { throw invalid("`\(key)` is required.") }
        return try BSONArguments.value(value, argument: key)
    }
}

/// Conversions from JSON arguments to BSON.
enum BSONArguments {
    static func document(_ value: JSONValue, argument: String) throws(ToolFailure) -> BSONDocument {
        let text: String
        switch value {
        case .object: text = value.jsonText
        case .string(let string): text = string
        default: throw invalid("`\(argument)` must be an object or an Extended JSON string.")
        }
        let document: BSONDocument
        do {
            document = try EJSONText.document(from: text)
        } catch {
            throw invalid("`\(argument)` isn't valid Extended JSON: \(error.englishMessage)")
        }
        try rejectDuplicateKeys(.document(document), argument: argument)
        return document
    }

    /// Extended JSON strings keep duplicate keys, and checks that look a key up (`$rename`, `$lookup.from`) see only
    /// the first while the server may apply both. Arguments with duplicates are refused outright.
    static func rejectDuplicateKeys(_ value: BSONValue, argument: String) throws(ToolFailure) {
        guard let key = duplicateKey(in: value) else { return }
        throw invalid("`\(argument)` has the key “\(key)” more than once in one object.")
    }

    static func duplicateKey(in value: BSONValue) -> String? {
        switch value {
        case .document(let document):
            var seen = Set<String>()
            for element in document {
                if !seen.insert(element.key).inserted { return element.key }
                if let nested = duplicateKey(in: element.value) { return nested }
            }
            return nil
        case .array(let array):
            for element in array { if let nested = duplicateKey(in: element.value) { return nested } }
            return nil
        default:
            return nil
        }
    }

    static func value(_ value: JSONValue, argument: String) throws(ToolFailure) -> BSONValue {
        let wrapped = try document(.object(["v": value]), argument: argument)
        guard let inner = wrapped["v"] else { throw invalid("`\(argument)` is required.") }
        return inner
    }

    static func sort(_ value: JSONValue, argument: String) throws(ToolFailure) -> BSONDocument {
        switch value {
        case .object(let object) where object.count > 1:
            throw invalid(
                "`\(argument)` has several keys, and JSON objects don't keep their order. Pass an array such as "
                    + "[{\"createdAt\": -1}, {\"_id\": 1}] or an Extended JSON string instead.")
        case .array(let items):
            var elements: [(String, BSONValue)] = []
            for item in items {
                let part = try document(item, argument: argument)
                elements.append(contentsOf: part.map { ($0.key, $0.value) })
            }
            do {
                return try BSONDocument(elements)
            } catch {
                throw invalid("`\(argument)` isn't a valid sort.")
            }
        default:
            return try document(value, argument: argument)
        }
    }

    static func pipeline(_ value: JSONValue, argument: String) throws(ToolFailure) -> [BSONDocument] {
        switch value {
        case .string(let text):
            let wrapped: BSONDocument
            do {
                wrapped = try EJSONText.document(from: "{\"p\": \(text)\n}")
            } catch {
                throw invalid("`\(argument)` isn't a valid Extended JSON array: \(String(describing: error))")
            }
            guard case .array(let stages)? = wrapped["p"] else {
                throw invalid("`\(argument)` must be an array of stages.")
            }
            try rejectDuplicateKeys(.array(stages), argument: argument)
            return try stages.values.map { (stage) throws(ToolFailure) -> BSONDocument in
                guard case .document(let document) = stage else {
                    throw invalid("Every stage in `\(argument)` must be an object.")
                }
                return document
            }
        case .array(let stages):
            for (index, stage) in stages.enumerated() where hasAmbiguousSort(stage) {
                throw invalid(
                    "`\(argument)[\(index)]` contains a $sort with several keys, and JSON objects don't keep their "
                        + "order. Pass that stage (or the whole pipeline) as an Extended JSON string instead.")
            }
            return try stages.map { (stage) throws(ToolFailure) -> BSONDocument in
                try document(stage, argument: argument)
            }
        default:
            throw invalid("`\(argument)` must be an array of stages.")
        }
    }

    /// Whether a JSON (not string) stage holds a `$sort` object with more than one key, at any depth.
    static func hasAmbiguousSort(_ value: JSONValue) -> Bool {
        switch value {
        case .object(let object):
            for (key, child) in object {
                if key == "$sort", case .object(let spec) = child, spec.count > 1 { return true }
                if hasAmbiguousSort(child) { return true }
            }
            return false
        case .array(let array):
            return array.contains(where: hasAmbiguousSort)
        default:
            return false
        }
    }
}

func invalid(_ message: String) -> ToolFailure {
    ToolFailure(.invalidArgument, message)
}
