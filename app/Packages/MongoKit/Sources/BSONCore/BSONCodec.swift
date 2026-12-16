/// Reads and validates BSON from a byte buffer. Every access is bounds-checked; malformed input
/// produces a `BSONError`, never a crash.
struct BSONReader {
    let storage: [UInt8]

    // MARK: Primitives

    func int32(at offset: Int) throws(BSONError) -> Int32 {
        guard offset >= 0, offset + 4 <= storage.count else { throw .truncated(offset: offset) }
        return Int32(
            bitPattern: UInt32(storage[offset]) | UInt32(storage[offset + 1]) << 8
                | UInt32(storage[offset + 2]) << 16 | UInt32(storage[offset + 3]) << 24)
    }

    func uint64(at offset: Int) throws(BSONError) -> UInt64 {
        guard offset >= 0, offset + 8 <= storage.count else { throw .truncated(offset: offset) }
        var value: UInt64 = 0
        for i in 0..<8 { value |= UInt64(storage[offset + i]) << (8 * i) }
        return value
    }

    func bytes(at offset: Int, count: Int) throws(BSONError) -> ArraySlice<UInt8> {
        guard offset >= 0, count >= 0, offset + count <= storage.count else { throw .truncated(offset: offset) }
        return storage[offset..<offset + count]
    }

    /// A NUL-terminated UTF-8 string; returns it and the offset after the terminator.
    func cString(at offset: Int, limit: Int) throws(BSONError) -> (String, Int) {
        guard offset < limit, let nul = storage[offset..<limit].firstIndex(of: 0) else {
            throw .missingTerminator(offset: offset)
        }
        return (try utf8(storage[offset..<nul], at: offset), nul + 1)
    }

    /// An int32-length-prefixed string (length includes the trailing NUL); returns it and the next offset.
    func string(at offset: Int, limit: Int) throws(BSONError) -> (String, Int) {
        let length = Int(try int32(at: offset))
        let start = offset + 4
        guard length >= 1, start + length <= limit else { throw .invalidLength(offset: offset) }
        guard storage[start + length - 1] == 0 else { throw .missingTerminator(offset: start + length - 1) }
        return (try utf8(storage[start..<start + length - 1], at: start), start + length)
    }

    func utf8(_ bytes: ArraySlice<UInt8>, at offset: Int) throws(BSONError) -> String {
        guard let string = String(validating: bytes, as: UTF8.self) else { throw .invalidUTF8(offset: offset) }
        return string
    }

    // MARK: Documents

    /// Validates the document starting at `offset` (recursively) and returns the offset just past it.
    func validateDocument(at offset: Int, depth: Int) throws(BSONError) -> Int {
        guard depth <= BSONDocument.maxDepth else { throw .invalidValue("BSON nested too deeply") }
        let length = Int(try int32(at: offset))
        let end = offset + length
        guard length >= 5, end <= storage.count else { throw .invalidLength(offset: offset) }
        guard storage[end - 1] == 0 else { throw .missingTerminator(offset: end - 1) }
        var cursor = offset + 4
        while cursor < end - 1 {
            cursor = try validateElement(at: cursor, documentEnd: end, depth: depth)
        }
        guard cursor == end - 1 else { throw .invalidLength(offset: offset) }
        return end
    }

    private func validateElement(at offset: Int, documentEnd: Int, depth: Int) throws(BSONError) -> Int {
        let type = storage[offset]
        let (_, valueStart) = try cString(at: offset + 1, limit: documentEnd - 1)
        let limit = documentEnd - 1
        switch type {
        case 0x03, 0x04:
            let end = try validateDocument(at: valueStart, depth: depth + 1)
            guard end <= limit else { throw .invalidLength(offset: valueStart) }
            return end
        case 0x0F:
            let total = Int(try int32(at: valueStart))
            let end = valueStart + total
            guard total >= 14, end <= limit else { throw .invalidLength(offset: valueStart) }
            let (_, scopeStart) = try string(at: valueStart + 4, limit: end)
            guard try validateDocument(at: scopeStart, depth: depth + 1) == end else {
                throw .invalidLength(offset: valueStart)
            }
            return end
        default:
            let (_, next) = try readValue(type: type, at: valueStart, limit: limit)
            return next
        }
    }

    /// Reads one element (type, key, value) of an already-validated document.
    func readElement(at offset: Int) throws(BSONError) -> (BSONDocument.Element, Int) {
        let type = storage[offset]
        let (key, valueStart) = try cString(at: offset + 1, limit: storage.count)
        let (value, next) = try readValue(type: type, at: valueStart, limit: storage.count)
        return (BSONDocument.Element(key: key, value: value), next)
    }

    /// Decodes the value of `type` at `offset`; `limit` bounds the enclosing document's content.
    func readValue(type: UInt8, at offset: Int, limit: Int) throws(BSONError) -> (BSONValue, Int) {
        func need(_ count: Int) throws(BSONError) {
            guard offset + count <= limit else { throw .truncated(offset: offset) }
        }
        switch type {
        case 0x01:
            try need(8)
            return (.double(Double(bitPattern: try uint64(at: offset))), offset + 8)
        case 0x02:
            let (s, next) = try string(at: offset, limit: limit)
            return (.string(s), next)
        case 0x03, 0x04:
            let length = Int(try int32(at: offset))
            guard length >= 5, offset + length <= limit else { throw .invalidLength(offset: offset) }
            let doc = BSONDocument(unchecked: storage, range: offset..<offset + length)
            return (type == 0x03 ? .document(doc) : .array(doc), offset + length)
        case 0x05:
            let length = Int(try int32(at: offset))
            guard length >= 0, offset + 5 + length <= limit else { throw .invalidLength(offset: offset) }
            let subtype = storage[offset + 4]
            var data = Array(try bytes(at: offset + 5, count: length))
            if subtype == BSONBinary.oldBinary {
                // Old binary: payload is itself prefixed with an int32 length that must equal length - 4.
                guard length >= 4, Int(try int32(at: offset + 5)) == length - 4 else {
                    throw .invalidLength(offset: offset + 5)
                }
                data.removeFirst(4)
            }
            return (.binary(BSONBinary(subtype: subtype, data: data)), offset + 5 + length)
        case 0x06:
            return (.undefined, offset)
        case 0x07:
            try need(12)
            return (.objectId(ObjectId(unchecked: Array(try bytes(at: offset, count: 12)))), offset + 12)
        case 0x08:
            try need(1)
            switch storage[offset] {
            case 0: return (.bool(false), offset + 1)
            case 1: return (.bool(true), offset + 1)
            default: throw .invalidBoolean(offset: offset)
            }
        case 0x09:
            try need(8)
            return (.date(Int64(bitPattern: try uint64(at: offset))), offset + 8)
        case 0x0A:
            return (.null, offset)
        case 0x0B:
            let (pattern, afterPattern) = try cString(at: offset, limit: limit)
            let (options, next) = try cString(at: afterPattern, limit: limit)
            return (.regex(BSONRegex(pattern: pattern, options: options)), next)
        case 0x0C:
            let (namespace, idStart) = try string(at: offset, limit: limit)
            guard idStart + 12 <= limit else { throw .truncated(offset: idStart) }
            let id = ObjectId(unchecked: Array(try bytes(at: idStart, count: 12)))
            return (.dbPointer(namespace: namespace, id: id), idStart + 12)
        case 0x0D:
            let (code, next) = try string(at: offset, limit: limit)
            return (.code(code), next)
        case 0x0E:
            let (symbol, next) = try string(at: offset, limit: limit)
            return (.symbol(symbol), next)
        case 0x0F:
            let total = Int(try int32(at: offset))
            guard total >= 14, offset + total <= limit else { throw .invalidLength(offset: offset) }
            let (code, scopeStart) = try string(at: offset + 4, limit: offset + total)
            let scopeLength = Int(try int32(at: scopeStart))
            guard scopeStart + scopeLength == offset + total else { throw .invalidLength(offset: offset) }
            let scope = BSONDocument(unchecked: storage, range: scopeStart..<scopeStart + scopeLength)
            return (.codeWithScope(code: code, scope: scope), offset + total)
        case 0x10:
            try need(4)
            return (.int32(try int32(at: offset)), offset + 4)
        case 0x11:
            try need(8)
            let raw = try uint64(at: offset)
            return (.timestamp(BSONTimestamp(t: UInt32(raw >> 32), i: UInt32(truncatingIfNeeded: raw))), offset + 8)
        case 0x12:
            try need(8)
            return (.int64(Int64(bitPattern: try uint64(at: offset))), offset + 8)
        case 0x13:
            try need(16)
            let decimal = Decimal128(low: try uint64(at: offset), high: try uint64(at: offset + 8))
            return (.decimal128(decimal), offset + 16)
        case 0xFF:
            return (.minKey, offset)
        case 0x7F:
            return (.maxKey, offset)
        default:
            throw .unknownType(type, offset: offset - 1)
        }
    }
}

/// Encodes BSON. What BSON can't represent (a NUL inside a key or a regex's pattern or options, a document past the
/// int32 length) throws instead of producing bytes that would misparse, so its output is always valid BSON.
struct BSONWriter {
    var bytes: [UInt8] = []

    mutating func appendInt32(_ value: Int32) {
        let bits = UInt32(bitPattern: value)
        bytes += [
            UInt8(truncatingIfNeeded: bits), UInt8(truncatingIfNeeded: bits >> 8),
            UInt8(truncatingIfNeeded: bits >> 16), UInt8(truncatingIfNeeded: bits >> 24),
        ]
    }

    mutating func appendUInt64(_ value: UInt64) {
        for i in 0..<8 { bytes.append(UInt8(truncatingIfNeeded: value >> (8 * i))) }
    }

    /// A C string ends at its first NUL, so an embedded one would cut the string short and shift every later byte.
    mutating func appendCString(_ string: String, _ what: String) throws(BSONError) {
        guard !string.utf8.contains(0) else { throw .invalidValue("BSON \(what) can't contain NUL") }
        appendUncheckedCString(string)
    }

    // Appending a string's UTF-8 view directly: an intermediate array per string was a measurable share of encoding
    // large documents (QA F-M11-5).
    private mutating func appendUncheckedCString(_ string: String) {
        bytes.append(contentsOf: string.utf8)
        bytes.append(0)
    }

    mutating func appendString(_ string: String) {
        appendInt32(Int32(string.utf8.count + 1))
        bytes.append(contentsOf: string.utf8)
        bytes.append(0)
    }

    /// Writes a length placeholder, runs `body`, then patches the length.
    private mutating func withLengthPrefix(_ body: (inout BSONWriter) throws(BSONError) -> Void) throws(BSONError) {
        let start = bytes.count
        appendInt32(0)
        try body(&self)
        guard let length = Int32(exactly: bytes.count - start) else {
            throw .invalidValue("BSON document is larger than 2 GB")
        }
        for i in 0..<4 { bytes[start + i] = UInt8(truncatingIfNeeded: UInt32(bitPattern: length) >> (8 * i)) }
    }

    mutating func appendDocument(_ elements: some Sequence<(String, BSONValue)>) throws(BSONError) {
        try withLengthPrefix { (writer: inout BSONWriter) throws(BSONError) in
            for (key, value) in elements {
                writer.bytes.append(value.typeByte)
                try writer.appendCString(key, "keys")
                try writer.appendValue(value)
            }
            writer.bytes.append(0)
        }
    }

    mutating func appendArray(_ values: some Sequence<BSONValue>) throws(BSONError) {
        // Keys "0", "1", … written as they go, without building an array of (key, value) pairs first.
        try withLengthPrefix { (writer: inout BSONWriter) throws(BSONError) in
            for (index, value) in values.enumerated() {
                writer.bytes.append(value.typeByte)
                writer.appendUncheckedCString(String(index))
                try writer.appendValue(value)
            }
            writer.bytes.append(0)
        }
    }

    /// Appends `value` as it follows its type byte and key in a document. Only a regex can fail (see `appendCString`).
    mutating func appendValue(_ value: BSONValue) throws(BSONError) {
        if case .regex(let regex) = value {
            try appendCString(regex.pattern, "regular expressions")
            try appendCString(regex.options, "regular expression options")
        } else {
            appendEncoding(of: value)
        }
    }

    /// `appendValue` without the NUL check, for comparing and hashing values: a regex with NUL has no valid
    /// encoding, but it still needs bytes that tell it apart from other values.
    mutating func appendEncoding(of value: BSONValue) {
        switch value {
        case .double(let d): appendUInt64(d.bitPattern)
        case .string(let s), .code(let s), .symbol(let s): appendString(s)
        case .document(let doc), .array(let doc): bytes += doc.storage[doc.range]
        case .binary(let binary):
            if binary.subtype == BSONBinary.oldBinary {
                appendInt32(Int32(binary.data.count + 4))
                bytes.append(binary.subtype)
                appendInt32(Int32(binary.data.count))
            } else {
                appendInt32(Int32(binary.data.count))
                bytes.append(binary.subtype)
            }
            bytes += binary.data
        case .undefined, .null, .minKey, .maxKey: break
        case .objectId(let id): bytes += id.bytes
        case .bool(let b): bytes.append(b ? 1 : 0)
        case .date(let ms): appendUInt64(UInt64(bitPattern: ms))
        case .regex(let regex):
            appendUncheckedCString(regex.pattern)
            appendUncheckedCString(regex.options)
        case .dbPointer(let namespace, let id):
            appendString(namespace)
            bytes += id.bytes
        case .codeWithScope(let code, let scope):
            let utf8Count = code.utf8.count
            appendInt32(Int32(4 + 4 + utf8Count + 1 + scope.byteCount))
            appendString(code)
            bytes += scope.storage[scope.range]
        case .int32(let i): appendInt32(i)
        case .timestamp(let ts): appendUInt64(UInt64(ts.t) << 32 | UInt64(ts.i))
        case .int64(let i): appendUInt64(UInt64(bitPattern: i))
        case .decimal128(let d):
            appendUInt64(d.low)
            appendUInt64(d.high)
        }
    }
}
