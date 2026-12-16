/// An IEEE 754-2008 decimal128 value in BID encoding, stored bit-exactly.
///
/// Values are never routed through `Double`: `description` produces the canonical string defined by
/// the BSON Decimal128 spec, and `init?(_:)` parses decimal strings *exactly* — a string that would
/// need rounding (more than 34 significant digits that aren't trailing zeros, or an out-of-range
/// exponent that can't be clamped) is rejected rather than silently changed.
///
/// Equality is bitwise, so `1.0` and `1.00` (different exponents) are distinct, as in BSON.
public struct Decimal128: Sendable, Hashable, CustomStringConvertible {
    /// Low 64 bits (bytes 0–7 in BSON's little-endian layout).
    public let low: UInt64
    /// High 64 bits (bytes 8–15): sign, combination field, exponent and the top of the coefficient.
    public let high: UInt64

    static let exponentBias = 6176
    static let minExponent = -6176
    static let maxExponent = 6111
    static let maxSignificandDigits = 34
    static let maxSignificand = UInt128(9_999_999_999_999_999_999_999_999_999_999_999)

    public init(low: UInt64, high: UInt64) {
        self.low = low
        self.high = high
    }

    /// 16 bytes, little-endian as stored in BSON.
    public init?(bytes: some Collection<UInt8>) {
        guard bytes.count == 16 else { return nil }
        var low: UInt64 = 0
        var high: UInt64 = 0
        for (i, byte) in bytes.enumerated() {
            if i < 8 { low |= UInt64(byte) << (8 * i) } else { high |= UInt64(byte) << (8 * (i - 8)) }
        }
        self.init(low: low, high: high)
    }

    /// Little-endian BSON bytes.
    public var bytes: [UInt8] {
        (0..<8).map { UInt8(truncatingIfNeeded: low >> (8 * $0)) }
            + (0..<8).map { UInt8(truncatingIfNeeded: high >> (8 * $0)) }
    }

    public var isNegative: Bool { high >> 63 == 1 }
    public var isNaN: Bool { (high >> 58) & 0x1F == 0x1F }
    public var isInfinite: Bool { (high >> 58) & 0x1F == 0x1E }

    // MARK: - To string

    public var description: String {
        if isNaN { return "NaN" }
        if isInfinite { return isNegative ? "-Infinity" : "Infinity" }

        let (exponent, significand) = decode()
        let digits = significand == 0 ? "0" : String(significand)
        let count = digits.count
        let scientificExponent = exponent + count - 1
        var result = isNegative ? "-" : ""

        if exponent > 0 || scientificExponent < -6 {
            result += String(digits.prefix(1))
            if count > 1 { result += "." + digits.dropFirst() }
            result += "E" + (scientificExponent >= 0 ? "+" : "") + String(scientificExponent)
        } else if exponent == 0 {
            result += digits
        } else {
            let radixPosition = count + exponent
            if radixPosition > 0 {
                result += digits.prefix(radixPosition) + "." + digits.dropFirst(radixPosition)
            } else {
                result += "0." + String(repeating: "0", count: -radixPosition) + digits
            }
        }
        return result
    }

    /// Unbiased exponent and coefficient. Non-canonical coefficients (> 10³⁴−1) read as zero, per spec.
    func decode() -> (exponent: Int, significand: UInt128) {
        let biased: UInt64
        var significand: UInt128
        if (high >> 61) & 0x3 == 0x3 {
            // "11" combination prefix: the implied coefficient is ≥ 2¹¹³, always non-canonical → 0.
            biased = (high >> 47) & 0x3FFF
            significand = 0
        } else {
            biased = (high >> 49) & 0x3FFF
            significand = UInt128(high & 0x1_FFFF_FFFF_FFFF) << 64 | UInt128(low)
            if significand > Self.maxSignificand { significand = 0 }
        }
        return (Int(biased) - Self.exponentBias, significand)
    }

    // MARK: - From string

    /// Parses a decimal string exactly: `123`, `-1.50`, `1E+3`, `.5`, `Infinity`, `-Inf`, `NaN`.
    /// Returns nil for malformed input or values that can't be represented without rounding.
    public init?(_ string: String) {
        var scalars = Substring(string)
        var negative = false
        if let first = scalars.first, first == "+" || first == "-" {
            negative = first == "-"
            scalars = scalars.dropFirst()
        }
        let lower = scalars.lowercased()
        if lower == "inf" || lower == "infinity" {
            self.init(low: 0, high: (negative ? 1 << 63 : 0) | 0x7800_0000_0000_0000)
            return
        }
        if lower == "nan" {
            self.init(low: 0, high: 0x7C00_0000_0000_0000)
            return
        }

        // Coefficient digits with at most one decimal point.
        var digits: [UInt8] = []
        var sawPoint = false
        var fractionDigits = 0
        var index = scalars.startIndex
        while index < scalars.endIndex, let ascii = scalars[index].asciiValue {
            if ascii == UInt8(ascii: ".") {
                guard !sawPoint else { return nil }
                sawPoint = true
            } else if ascii >= UInt8(ascii: "0"), ascii <= UInt8(ascii: "9") {
                digits.append(ascii - UInt8(ascii: "0"))
                if sawPoint { fractionDigits += 1 }
            } else {
                break
            }
            index = scalars.index(after: index)
        }
        guard !digits.isEmpty else { return nil }

        // Optional exponent.
        var exponent = 0
        if index < scalars.endIndex {
            guard scalars[index] == "e" || scalars[index] == "E" else { return nil }
            var rest = scalars[scalars.index(after: index)...]
            var exponentNegative = false
            if let sign = rest.first, sign == "+" || sign == "-" {
                exponentNegative = sign == "-"
                rest = rest.dropFirst()
            }
            guard !rest.isEmpty, rest.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            // Saturate absurd exponents; anything beyond this range can't be represented anyway.
            let magnitude = Int(rest.suffix(9)) ?? 0
            exponent = rest.count > 9 ? 1_000_000_000 : magnitude
            if exponentNegative { exponent = -exponent }
        }
        exponent -= fractionDigits

        // Strip leading zeros (keep one) in a single pass: removing them one at a time copies the array per zero.
        digits.removeFirst(digits.firstIndex { $0 != 0 } ?? digits.count - 1)

        if digits.allSatisfy({ $0 == 0 }) {
            // Zero: the exponent clamps into range without changing the value.
            exponent = min(max(exponent, Self.minExponent), Self.maxExponent)
            self.init(sign: negative, exponent: exponent, significand: 0)
            return
        }

        // Too many digits: only trailing zeros may be dropped (exact).
        while digits.count > Self.maxSignificandDigits {
            guard digits.last == 0 else { return nil }
            digits.removeLast()
            exponent += 1
        }
        // Exponent too large: pad the coefficient with zeros while it fits (clamping).
        while exponent > Self.maxExponent {
            guard digits.count < Self.maxSignificandDigits else { return nil }
            digits.append(0)
            exponent -= 1
        }
        // Exponent too small: drop trailing zeros only (exact).
        while exponent < Self.minExponent {
            guard digits.count > 1, digits.last == 0 else { return nil }
            digits.removeLast()
            exponent += 1
        }

        let significand = digits.reduce(UInt128(0)) { $0 * 10 + UInt128($1) }
        self.init(sign: negative, exponent: exponent, significand: significand)
    }

    init(sign: Bool, exponent: Int, significand: UInt128) {
        let biased = UInt64(exponent + Self.exponentBias)
        let high = (sign ? UInt64(1) << 63 : 0) | biased << 49 | UInt64(truncatingIfNeeded: significand >> 64)
        self.init(low: UInt64(truncatingIfNeeded: significand), high: high)
    }
}
