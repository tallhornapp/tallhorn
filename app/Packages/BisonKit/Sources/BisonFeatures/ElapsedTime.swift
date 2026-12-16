import Foundation

/// How long a request took, as every status line shows it: "< 1 ms", "18 ms", "2.4 s". One formatter, so the
/// Query Builder and Documents agree (QA F-M22-1: "0 ms" in one, "< 1 ms" in the other).
nonisolated public enum ElapsedTime {
    public static func format(_ duration: Duration, locale: Locale = .current) -> String {
        let millis = Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
        if millis < 1 { return String(localized: "documents.underOneMillisecond", defaultValue: "< 1 ms") }
        if millis < 1_000 {
            return String(localized: "documents.milliseconds", defaultValue: "\(Int(millis.rounded())) ms")
        }
        let seconds = (millis / 1_000).formatted(.number.precision(.fractionLength(1)).locale(locale))
        return String(localized: "documents.seconds", defaultValue: "\(seconds) s")
    }
}
