/// A BSON document, stored as its exact bytes.
///
/// Construction validates the whole structure once (every nested document, string and length), so
/// reading afterwards never fails. Nested documents are zero-copy slices of the same storage. Key
/// order and duplicate keys are preserved exactly as encoded.
public struct BSONDocument: Sendable {
    let storage: [UInt8]
    let range: Range<Int>

    /// Nesting limit, protecting against stack exhaustion on hostile input (MongoDB allows 100).
    public static let maxDepth = 200

    /// Validates and wraps BSON bytes.
    public init(bytes: [UInt8]) throws(BSONError) {
        var reader = BSONReader(storage: bytes)
        let end = try reader.validateDocument(at: 0, depth: 0)
        guard end == bytes.count else { throw BSONError.invalidLength(offset: 0) }
        self.storage = bytes
        self.range = 0..<bytes.count
    }

    /// Trusted slice of already-validated storage.
    init(unchecked storage: [UInt8], range: Range<Int>) {
        self.storage = storage
        self.range = range
    }

    /// An empty document.
    public init() {
        self.init(unchecked: [5, 0, 0, 0, 0], range: 0..<5)
    }

    /// Builds a document from ordered key/value pairs. Throws for what BSON can't encode: a NUL in a key, or in a
    /// regex's pattern or options. The writer refuses those, so the bytes it wraps are always valid.
    public init(_ elements: some Sequence<(String, BSONValue)>) throws(BSONError) {
        var writer = BSONWriter()
        try writer.appendDocument(elements)
        self.init(unchecked: writer.bytes, range: 0..<writer.bytes.count)
    }

    /// Builds an array document (keys "0", "1", …). A regex with NUL in its pattern or options can't be encoded:
    /// whatever turns user input into a regex must refuse NUL first (the shell parser does), so one here is a
    /// programming error, like a NUL in a literal key.
    public init(array values: some Sequence<BSONValue>) {
        var writer = BSONWriter()
        do {
            try writer.appendArray(values)
        } catch {
            preconditionFailure("invalid BSON array element: \(error)")
        }
        self.init(unchecked: writer.bytes, range: 0..<writer.bytes.count)
    }

    /// The exact encoded bytes.
    public var bytes: [UInt8] { Array(storage[range]) }
    public var byteCount: Int { range.count }
    public var isEmpty: Bool { range.count <= 5 }

    public var keys: [String] { map(\.key) }
    public var values: [BSONValue] { map(\.value) }
    public var count: Int { reduce(0) { count, _ in count + 1 } }

    /// The first value for `key`, or nil. Linear in the number of elements.
    public subscript(key: String) -> BSONValue? {
        first { $0.key == key }?.value
    }

    /// Resolves a dotted path (`"a.b.0"`) through nested documents and arrays.
    public subscript(path path: String) -> BSONValue? {
        var current: BSONValue = .document(self)
        for component in path.split(separator: ".", omittingEmptySubsequences: false) {
            switch current {
            case .document(let doc), .array(let doc):
                guard let next = doc[String(component)] else { return nil }
                current = next
            default:
                return nil
            }
        }
        return current
    }
}

extension BSONDocument: Sequence {
    public struct Element: Sendable {
        public let key: String
        public let value: BSONValue
    }

    public struct Iterator: IteratorProtocol {
        var reader: BSONReader
        var offset: Int
        let end: Int

        public mutating func next() -> Element? {
            guard offset < end - 1 else { return nil }
            // Storage was validated at construction, so decoding can't fail here.
            guard let (element, next) = try? reader.readElement(at: offset) else { return nil }
            offset = next
            return element
        }
    }

    public func makeIterator() -> Iterator {
        Iterator(reader: BSONReader(storage: storage), offset: range.lowerBound + 4, end: range.upperBound)
    }
}

extension BSONDocument: Hashable {
    public static func == (lhs: BSONDocument, rhs: BSONDocument) -> Bool {
        lhs.storage[lhs.range].elementsEqual(rhs.storage[rhs.range])
    }

    public func hash(into hasher: inout Hasher) {
        for byte in storage[range] { hasher.combine(byte) }
    }
}

extension BSONDocument: ExpressibleByDictionaryLiteral {
    /// Literal documents keep the written key order. A NUL in a literal key is a programming error.
    public init(dictionaryLiteral elements: (String, BSONValue)...) {
        do {
            try self.init(elements)
        } catch {
            preconditionFailure("invalid BSON document literal: \(error)")
        }
    }
}
