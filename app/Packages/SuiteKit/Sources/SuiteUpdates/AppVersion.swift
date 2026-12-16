/// A version of an app or of macOS: two or three numbers of one to four digits, joined by dots ("1.4", "1.10.0").
///
/// Nothing else can be one, so a version read from a server is safe to show: its text holds only the digits 0–9 and
/// dots, in every language.
public struct AppVersion: Sendable, CustomStringConvertible {
    /// The version as it was written: "1.4" stays "1.4", although it equals "1.4.0".
    public let description: String
    /// Always three numbers; a missing third is 0.
    private let numbers: [Int]

    /// Nil for anything but two or three numbers of one to four ASCII digits. A leading zero ("1.04") is refused, since
    /// it would read as another version than the one it equals.
    public init?(_ text: String) {
        let zero = UInt8(ascii: "0")
        let nine = UInt8(ascii: "9")
        // Bytes, not characters: `Character.isNumber` also accepts other scripts' digits ("١.٤.٠").
        let parts = text.utf8.split(separator: UInt8(ascii: "."), maxSplits: 3, omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count) else { return nil }
        var numbers: [Int] = []
        for part in parts {
            guard (1...4).contains(part.count), part.allSatisfy({ (zero...nine).contains($0) }),
                part.count == 1 || part.first != zero
            else { return nil }
            numbers.append(part.reduce(0) { $0 * 10 + Int($1 - zero) })
        }
        if numbers.count == 2 { numbers.append(0) }
        self.numbers = numbers
        description = text
    }
}

extension AppVersion: Comparable, Hashable {
    public static func == (lhs: AppVersion, rhs: AppVersion) -> Bool { lhs.numbers == rhs.numbers }

    public static func < (lhs: AppVersion, rhs: AppVersion) -> Bool {
        lhs.numbers.lexicographicallyPrecedes(rhs.numbers)
    }

    public func hash(into hasher: inout Hasher) { hasher.combine(numbers) }
}
