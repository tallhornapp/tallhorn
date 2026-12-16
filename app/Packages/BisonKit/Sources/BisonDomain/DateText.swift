import BSONCore
import Foundation

/// ISO-8601 date text for BSON dates (epoch milliseconds) in any time zone, done with integer arithmetic so
/// milliseconds are never rounded (EDT-08).
enum DateText {
    /// Epoch milliseconds of 0000-01-01T00:00:00.000Z and 9999-12-31T23:59:59.999Z.
    static let representable: ClosedRange<Int64> = -62_167_219_200_000...253_402_300_799_999

    static func format(_ ms: Int64, timeZone: TimeZone) -> String {
        let offset = offsetSeconds(timeZone, atUTCMillis: ms)
        let (local, overflow) = ms.addingReportingOverflow(Int64(offset) * 1000)
        guard !overflow, representable.contains(local) else { return String(ms) }
        return String(ShellSyntax.isoString(local).dropLast()) + suffix(offset)
    }

    /// `Z`, `+02:00`, `-09:30`, or `+00:09:21` for historical offsets with seconds.
    static func suffix(_ offset: Int) -> String {
        guard offset != 0 else { return "Z" }
        let magnitude = abs(offset)
        func pad(_ value: Int) -> String { value < 10 ? "0\(value)" : String(value) }
        var text = (offset < 0 ? "-" : "+") + pad(magnitude / 3600) + ":" + pad(magnitude / 60 % 60)
        if magnitude % 60 != 0 { text += ":" + pad(magnitude % 60) }
        return text
    }

    static func offsetSeconds(_ timeZone: TimeZone, atUTCMillis ms: Int64) -> Int {
        timeZone.secondsFromGMT(for: Date(timeIntervalSince1970: TimeInterval(ms) / 1000))
    }

    /// Parses epoch milliseconds (`1727526300123`) or `YYYY-MM-DD[(T| )hh:mm[:ss[.fff]]][Z|±hh[:mm[:ss]]]`.
    /// Text without an offset is wall-clock time in `timeZone`. More than three fraction digits is rejected
    /// rather than rounded.
    static func parse(_ text: String, timeZone: TimeZone) -> Int64? {
        if let ms = Int64(text) { return ms }
        var scanner = Scanner(bytes: Array(text.utf8))

        guard let year = scanner.number(digits: 4...4), scanner.take("-"), let month = scanner.number(digits: 1...2),
            scanner.take("-"), let day = scanner.number(digits: 1...2),
            (1...12).contains(month), (1...daysInMonth(year: year, month: month)).contains(day)
        else { return nil }

        var hour: Int64 = 0
        var minute: Int64 = 0
        var second: Int64 = 0
        var fraction: Int64 = 0
        if scanner.take("T") || scanner.take("t") || scanner.take(" ") {
            guard let h = scanner.number(digits: 1...2), scanner.take(":"), let m = scanner.number(digits: 1...2),
                h < 24, m < 60
            else { return nil }
            (hour, minute) = (h, m)
            if scanner.take(":") {
                guard let s = scanner.number(digits: 1...2), s < 60 else { return nil }
                second = s
                if scanner.take(".") {
                    guard let (value, count) = scanner.digits(), count <= 3 else { return nil }
                    fraction = value * [100, 10, 1][count - 1]
                }
            }
        }
        scanner.skipSpaces()

        let days = daysFromCivil(year: year, month: month, day: day)
        let naive = ((days * 24 + hour) * 60 + minute) * 60_000 + second * 1000 + fraction
        if scanner.isAtEnd {
            let guess = naive - Int64(offsetSeconds(timeZone, atUTCMillis: naive)) * 1000
            return naive - Int64(offsetSeconds(timeZone, atUTCMillis: guess)) * 1000
        }
        guard let offset = scanner.offset(), scanner.isAtEnd else { return nil }
        return naive - offset * 1000
    }

    static func isLeap(_ year: Int64) -> Bool {
        year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
    }

    static func daysInMonth(year: Int64, month: Int64) -> Int64 {
        switch month {
        case 2: isLeap(year) ? 29 : 28
        case 4, 6, 9, 11: 30
        default: 31
        }
    }

    /// Howard Hinnant's days-from-civil (proleptic Gregorian); inverse of `ShellSyntax.civil(fromDays:)`.
    static func daysFromCivil(year: Int64, month: Int64, day: Int64) -> Int64 {
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * ((month + 9) % 12) + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }

    struct Scanner {
        let bytes: [UInt8]
        var index = 0

        var isAtEnd: Bool { index == bytes.count }

        mutating func take(_ character: Character) -> Bool {
            guard index < bytes.count, let ascii = character.asciiValue, bytes[index] == ascii else { return false }
            index += 1
            return true
        }

        mutating func skipSpaces() {
            while take(" ") {}
        }

        /// A run of ASCII digits: its value and length.
        mutating func digits() -> (Int64, Int)? {
            let start = index
            var value: Int64 = 0
            while index < bytes.count, index - start < 9, bytes[index] >= UInt8(ascii: "0"),
                bytes[index] <= UInt8(ascii: "9")
            {
                value = value * 10 + Int64(bytes[index] - UInt8(ascii: "0"))
                index += 1
            }
            return index > start ? (value, index - start) : nil
        }

        mutating func number(digits allowed: ClosedRange<Int>) -> Int64? {
            guard let (value, count) = digits(), allowed.contains(count) else { return nil }
            return value
        }

        /// `Z`, `±hh`, `±hhmm`, `±hh:mm` or `±hh:mm:ss`, in seconds east of UTC.
        mutating func offset() -> Int64? {
            if take("Z") || take("z") { return 0 }
            let sign: Int64
            if take("+") {
                sign = 1
            } else if take("-") {
                sign = -1
            } else {
                return nil
            }
            guard let (value, count) = digits() else { return nil }
            var hours = value
            var minutes: Int64 = 0
            var seconds: Int64 = 0
            switch count {
            case 2:
                if take(":") {
                    guard let m = number(digits: 2...2) else { return nil }
                    minutes = m
                    if take(":") {
                        guard let s = number(digits: 2...2) else { return nil }
                        seconds = s
                    }
                }
            case 4:
                (hours, minutes) = (value / 100, value % 100)
            default:
                return nil
            }
            guard hours <= 18, minutes < 60, seconds < 60 else { return nil }
            return sign * (hours * 3600 + minutes * 60 + seconds)
        }
    }
}
