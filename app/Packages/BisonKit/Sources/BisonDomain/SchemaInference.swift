import BSONCore

/// Infers a `CollectionSchema` from sampled documents (SCH-01). Pure and synchronous: call it from a
/// `@concurrent` context (as `sample(_:using:size:options:)` does), never on the main actor.
///
/// - Presence counts documents containing a path at least once; type frequencies count values.
/// - Enum detection: a path exposes `enumValues` when its scalar values of an enum-friendly type (string,
///   int32, int64, double, decimal, bool) have fewer than `Options.enumThreshold` distinct values, at least
///   one value repeats (so unique keys like `_id` in a small sample aren't enums), and no string is longer
///   than `Options.maxEnumStringLength` UTF-8 bytes. Other types at the same path are ignored.
/// - Nesting deeper than `Options.maxDepth` is recorded as a type but not descended into.
public enum SchemaInference {
    public struct Options: Sendable, Hashable {
        public var maxExamples: Int
        /// A path is an enum only with fewer distinct values than this.
        public var enumThreshold: Int
        public var maxEnumStringLength: Int
        /// Sub-document/array levels to descend (top-level fields are depth 1).
        public var maxDepth: Int
        /// Paths to track at most; more are dropped and the schema is marked truncated.
        public var maxFields: Int

        public init(
            maxExamples: Int = 5, enumThreshold: Int = 20, maxEnumStringLength: Int = 100, maxDepth: Int = 20,
            maxFields: Int = 5_000
        ) {
            self.maxExamples = maxExamples
            self.enumThreshold = enumThreshold
            self.maxEnumStringLength = maxEnumStringLength
            self.maxDepth = maxDepth
            self.maxFields = maxFields
        }
    }

    /// `$sample` size used by default (SCH-01).
    public static let defaultSampleSize = 1_000

    /// Samples `namespace` through `client` and infers its schema off the caller's actor.
    @concurrent
    public static func sample(
        _ namespace: MongoNamespace, using client: any DatabaseClient, size: Int = defaultSampleSize,
        options: Options = Options()
    ) async throws -> CollectionSchema {
        let documents = try await client.sample(size, in: namespace)
        try Task.checkCancellation()
        return infer(from: documents, options: options)
    }

    public static func infer(from documents: [BSONDocument], options: Options = Options()) -> CollectionSchema {
        var builder = Builder(options: options)
        for (index, document) in documents.enumerated() {
            builder.visit(document, parent: nil, depth: 1, documentIndex: index)
        }
        return builder.schema(sampleSize: documents.count)
    }

    /// Hashable identity for enum candidates; cheaper than hashing `BSONValue` (which encodes it).
    private enum EnumKey: Hashable {
        case string(String)
        case int32(Int32)
        case int64(Int64)
        case double(UInt64)
        case decimal(Decimal128)
        case bool(Bool)
    }

    private struct TypeCounter {
        var counts: [(type: FieldType, count: Int)] = []
        var total = 0

        mutating func add(_ type: FieldType) {
            total += 1
            if let index = counts.firstIndex(where: { $0.type == type }) {
                counts[index].count += 1
            } else {
                counts.append((type, 1))
            }
        }

        var frequencies: [TypeFrequency] {
            // Stable sort: ties keep first-seen order.
            counts.enumerated()
                .sorted {
                    $0.element.count != $1.element.count ? $0.element.count > $1.element.count : $0.offset < $1.offset
                }
                .map {
                    TypeFrequency(
                        type: $0.element.type, count: $0.element.count,
                        fraction: Double($0.element.count) / Double(total))
                }
        }
    }

    private struct FieldBuilder {
        let components: [String]
        var children: [String: Int] = [:]
        var lastDocument = -1
        var documentCount = 0
        var types = TypeCounter()
        var elementTypes = TypeCounter()
        var examples: [BSONValue] = []
        var enumCounts: [EnumKey: Int] = [:]
        var enumValues: [(key: EnumKey, value: BSONValue)] = []
        var enumOccurrences = 0
        var enumDisqualified = false
    }

    private struct Builder {
        let options: Options
        var fields: [FieldBuilder] = []
        var rootChildren: [String: Int] = [:]
        var truncated = false

        mutating func visit(_ document: BSONDocument, parent: Int?, depth: Int, documentIndex: Int) {
            for element in document {
                guard let field = field(named: element.key, parent: parent) else { continue }
                if fields[field].lastDocument != documentIndex {
                    fields[field].lastDocument = documentIndex
                    fields[field].documentCount += 1
                }
                fields[field].types.add(FieldType(element.value))
                record(element.value, at: field, depth: depth, documentIndex: documentIndex)
            }
        }

        /// Descends into containers and collects scalar statistics. The value's type is already counted.
        mutating func record(_ value: BSONValue, at field: Int, depth: Int, documentIndex: Int) {
            switch value {
            case .document(let document):
                guard depth < options.maxDepth else { return }
                visit(document, parent: field, depth: depth + 1, documentIndex: documentIndex)
            case .array(let array):
                guard depth < options.maxDepth else { return }
                for element in array {
                    fields[field].elementTypes.add(FieldType(element.value))
                    record(element.value, at: field, depth: depth + 1, documentIndex: documentIndex)
                }
            default:
                addExample(value, at: field)
                addEnumCandidate(value, at: field)
            }
        }

        mutating func field(named key: String, parent: Int?) -> Int? {
            if let existing = parent.map({ fields[$0].children[key] }) ?? rootChildren[key] { return existing }
            guard fields.count < options.maxFields else {
                truncated = true
                return nil
            }
            let components = (parent.map { fields[$0].components } ?? []) + [key]
            fields.append(FieldBuilder(components: components))
            let index = fields.count - 1
            if let parent { fields[parent].children[key] = index } else { rootChildren[key] = index }
            return index
        }

        mutating func addExample(_ value: BSONValue, at field: Int) {
            guard fields[field].examples.count < options.maxExamples, !fields[field].examples.contains(value) else {
                return
            }
            fields[field].examples.append(value)
        }

        mutating func addEnumCandidate(_ value: BSONValue, at field: Int) {
            guard !fields[field].enumDisqualified else { return }
            let key: EnumKey
            switch value {
            case .string(let string):
                guard string.utf8.count <= options.maxEnumStringLength else {
                    disqualifyEnum(field)
                    return
                }
                key = .string(string)
            case .int32(let int): key = .int32(int)
            case .int64(let int): key = .int64(int)
            case .double(let double): key = .double(double.bitPattern)
            case .decimal128(let decimal): key = .decimal(decimal)
            case .bool(let bool): key = .bool(bool)
            default: return
            }
            fields[field].enumOccurrences += 1
            if let count = fields[field].enumCounts[key] {
                fields[field].enumCounts[key] = count + 1
            } else if fields[field].enumValues.count + 1 >= options.enumThreshold {
                disqualifyEnum(field)
            } else {
                fields[field].enumCounts[key] = 1
                fields[field].enumValues.append((key, value))
            }
        }

        mutating func disqualifyEnum(_ field: Int) {
            fields[field].enumDisqualified = true
            fields[field].enumCounts = [:]
            fields[field].enumValues = []
        }

        func schema(sampleSize: Int) -> CollectionSchema {
            let built = fields.map { field in
                FieldSchema(
                    path: field.components.joined(separator: "."), components: field.components,
                    documentCount: field.documentCount,
                    presence: sampleSize == 0 ? 0 : Double(field.documentCount) / Double(sampleSize),
                    types: field.types.frequencies, arrayElementTypes: field.elementTypes.frequencies,
                    examples: field.examples, enumValues: enumValues(of: field))
            }
            let idFirst = built.filter { $0.components.first == "_id" } + built.filter { $0.components.first != "_id" }
            return CollectionSchema(sampleSize: sampleSize, fields: idFirst, isTruncated: truncated)
        }

        func enumValues(of field: FieldBuilder) -> [BSONValue]? {
            guard !field.enumDisqualified, !field.enumValues.isEmpty,
                field.enumOccurrences > field.enumValues.count
            else { return nil }
            return field.enumValues.enumerated()
                .sorted { a, b in
                    let (ca, cb) = (field.enumCounts[a.element.key] ?? 0, field.enumCounts[b.element.key] ?? 0)
                    return ca != cb ? ca > cb : a.offset < b.offset
                }
                .map(\.element.value)
        }
    }
}
