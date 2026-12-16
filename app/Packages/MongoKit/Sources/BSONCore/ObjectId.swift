import Foundation
import Synchronization

/// A 12-byte MongoDB ObjectId: 4-byte big-endian seconds, 5-byte process-random value, 3-byte counter.
public struct ObjectId: Sendable, Hashable, Comparable, CustomStringConvertible {
    public let bytes: [UInt8]

    /// Wraps exactly 12 bytes.
    public init?(bytes: [UInt8]) {
        guard bytes.count == 12 else { return nil }
        self.bytes = bytes
    }

    /// Parses 24 hex characters (either case).
    public init?(hex: String) {
        guard hex.utf8.count == 24 else { return nil }
        var result: [UInt8] = []
        result.reserveCapacity(12)
        var iterator = hex.utf8.makeIterator()
        while let high = iterator.next(), let low = iterator.next() {
            guard let h = Self.nibble(high), let l = Self.nibble(low) else { return nil }
            result.append(h << 4 | l)
        }
        self.bytes = result
    }

    /// Generates a new ObjectId for `date` (defaults to now).
    public static func generate(at date: Date = Date()) -> ObjectId {
        let seconds = UInt32(truncatingIfNeeded: Int64(date.timeIntervalSince1970))
        let count = counter.withLock { value -> UInt32 in
            value = (value &+ 1) & 0xFF_FFFF
            return value
        }
        var bytes = withUnsafeBytes(of: seconds.bigEndian) { Array($0) }
        bytes += processUnique
        bytes += [UInt8(count >> 16 & 0xFF), UInt8(count >> 8 & 0xFF), UInt8(count & 0xFF)]
        return ObjectId(unchecked: bytes)
    }

    init(unchecked bytes: [UInt8]) { self.bytes = bytes }

    /// Lowercase hex, e.g. "650000000000000000000001".
    public var hex: String {
        String(unsafeUninitializedCapacity: 24) { buffer in
            for (i, byte) in bytes.enumerated() {
                buffer[i * 2] = Self.hexDigits[Int(byte >> 4)]
                buffer[i * 2 + 1] = Self.hexDigits[Int(byte & 0x0F)]
            }
            return 24
        }
    }

    public var description: String { hex }

    /// The creation time encoded in the first four bytes.
    public var timestamp: Date {
        let seconds = bytes[0..<4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        return Date(timeIntervalSince1970: TimeInterval(seconds))
    }

    public static func < (lhs: ObjectId, rhs: ObjectId) -> Bool { lhs.bytes.lexicographicallyPrecedes(rhs.bytes) }

    private static let hexDigits = Array("0123456789abcdef".utf8)
    private static let processUnique: [UInt8] = (0..<5).map { _ in UInt8.random(in: 0...255) }
    private static let counter = Mutex(UInt32.random(in: 0...0xFF_FFFF))

    private static func nibble(_ c: UInt8) -> UInt8? {
        switch c {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): c - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): c - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): c - UInt8(ascii: "A") + 10
        default: nil
        }
    }
}
