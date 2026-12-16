import BSONCore
import BisonDomain

/// An array value (`BSONValue` has no array literal).
func arr(_ values: BSONValue...) -> BSONValue { .array(BSONDocument(array: values)) }

/// A sub-document value from a document literal.
func obj(_ document: BSONDocument) -> BSONValue { .document(document) }

/// Deterministic random BSON documents and mutations for property-style tests (SplitMix64).
struct RandomBSON {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func int(_ range: ClosedRange<Int>) -> Int {
        range.lowerBound + Int(next() % UInt64(range.count))
    }

    mutating func chance(_ percent: Int) -> Bool { int(0...99) < percent }

    mutating func pick<T>(_ items: [T]) -> T { items[int(0...items.count - 1)] }

    mutating func bytes(_ count: Int) -> [UInt8] { (0..<count).map { _ in UInt8(truncatingIfNeeded: next()) } }

    /// Keys include numeric names, unicode, and a few that can't be written as update paths.
    static let keys = [
        "a", "b", "c", "name", "qty", "items", "meta", "tags", "x_1", "Zeta", "ключ", "日本", "0", "2", "10", "9",
        "a.b", "$weird", "",
    ]

    mutating func key(expressibleOnly: Bool) -> String {
        let key = pick(Self.keys)
        return expressibleOnly && !DocumentDiff.isExpressible(key) ? "k\(int(0...999))" : key
    }

    mutating func scalar() -> BSONValue {
        switch int(0...21) {
        case 0: return .double(pick([0.1, -0.0, 0, 1, 1e16, 5e-324, .nan, .infinity, -.infinity, 123.456]))
        case 1: return .string(pick(["", "hello", "héllo\n", "😀", "a\"b", "ключ"]))
        case 2: return .binary(BSONBinary(subtype: pick([0, 5, 0x80]), data: bytes(int(0...8))))
        case 3: return .binary(BSONBinary(subtype: BSONBinary.uuid, data: bytes(16)))
        case 4: return .undefined
        case 5: return .objectId(ObjectId(bytes: bytes(12))!)
        case 6: return .bool(chance(50))
        case 7: return .date(pick([0, -1, 1_727_526_300_123, Int64.max, Int64.min]))
        case 8: return .null
        case 9: return .regex(BSONRegex(pattern: pick(["^a", "x/y", ""]), options: pick(["", "i", "imx"])))
        case 10: return .dbPointer(namespace: "db.c", id: ObjectId(bytes: bytes(12))!)
        case 11: return .code("function() { return 1 }")
        case 12: return .symbol("sym")
        case 13: return .codeWithScope(code: "x", scope: ["x": 1])
        case 14: return .int32(pick([0, 1, -1, .max, .min]))
        case 15: return .timestamp(BSONTimestamp(t: UInt32(truncatingIfNeeded: next()), i: 1))
        case 16: return .int64(pick([9_007_199_254_740_993, .max, .min, 1]))
        case 17:
            return .decimal128(Decimal128(pick(["1.10", "1.1", "-0", "1E+3", "NaN", "-Infinity", "0.000001"]))!)
        case 18: return .minKey
        case 19: return .maxKey
        case 20: return .int32(Int32(truncatingIfNeeded: next() % 5))
        default: return .string("s\(int(0...3))")
        }
    }

    mutating func value(depth: Int) -> BSONValue {
        guard depth < 4 else { return scalar() }
        switch int(0...9) {
        case 0, 1: return .document(document(depth: depth + 1, expressibleOnly: chance(70)))
        case 2: return .array(BSONDocument(array: (0..<int(0...4)).map { _ in value(depth: depth + 1) }))
        default: return scalar()
        }
    }

    /// A document with unique keys.
    mutating func document(depth: Int, expressibleOnly: Bool) -> BSONDocument {
        var elements: [(String, BSONValue)] = []
        for _ in 0..<int(0...5) {
            let key = key(expressibleOnly: expressibleOnly)
            guard !elements.contains(where: { $0.0 == key }) else { continue }
            elements.append((key, value(depth: depth)))
        }
        return try! BSONDocument(elements)
    }

    /// A top-level document with `_id` first.
    mutating func topLevel(expressibleOnly: Bool = true) -> BSONDocument {
        let body = document(depth: 0, expressibleOnly: expressibleOnly).filter { $0.key != "_id" }
        return try! BSONDocument([("_id", .int32(Int32(int(0...9))))] + body.map { ($0.key, $0.value) })
    }

    /// Applies a few random edits: change, retype, delete, insert at a random position, swap, recurse.
    mutating func mutate(_ document: BSONDocument, depth: Int, protectID: Bool) -> BSONDocument {
        var elements = document.map { ($0.key, $0.value) }
        for _ in 0..<int(1...3) {
            let editable = elements.indices.filter { !(protectID && elements[$0].0 == "_id") }
            switch int(0...9) {
            case 0, 1, 2:
                guard let index = editable.isEmpty ? nil : pick(editable) else { continue }
                switch elements[index].1 {
                case .document(let sub) where depth < 4:
                    elements[index].1 = .document(mutate(sub, depth: depth + 1, protectID: false))
                case .array(let sub) where depth < 4:
                    elements[index].1 = .array(mutateArray(sub, depth: depth + 1))
                default:
                    elements[index].1 = value(depth: depth)
                }
            case 3:
                guard let index = editable.isEmpty ? nil : pick(editable) else { continue }
                elements[index].1 = scalar()
            case 4:
                guard let index = editable.isEmpty ? nil : pick(editable) else { continue }
                elements.remove(at: index)
            case 5, 6:
                let key = key(expressibleOnly: chance(80))
                guard !elements.contains(where: { $0.0 == key }) else { continue }
                let position =
                    chance(60) ? elements.count : int(protectID ? 1...max(1, elements.count) : 0...elements.count)
                elements.insert((key, value(depth: depth)), at: min(position, elements.count))
            case 7:
                guard editable.count >= 2, chance(40) else { continue }
                elements.swapAt(editable[0], editable[1])
            default:
                continue
            }
        }
        return try! BSONDocument(elements)
    }

    mutating func mutateArray(_ array: BSONDocument, depth: Int) -> BSONDocument {
        var values = array.values
        switch int(0...3) {
        case 0: values.append(scalar())
        case 1: if !values.isEmpty { values.removeLast() }
        default:
            if !values.isEmpty {
                let index = int(0...values.count - 1)
                values[index] =
                    switch values[index] {
                    case .document(let sub): .document(mutate(sub, depth: depth + 1, protectID: false))
                    default: value(depth: depth)
                    }
            }
        }
        return BSONDocument(array: values)
    }
}
