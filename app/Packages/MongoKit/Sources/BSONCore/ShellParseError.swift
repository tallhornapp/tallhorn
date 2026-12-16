/// Why query text couldn't be parsed, with the position the editor should underline.
///
/// Offsets and columns count UTF-16 code units (like `NSString` and `NSRange`); lines and columns are
/// 1-based. Errors at the end of the input have an empty `range` positioned at the end.
public struct ShellParseError: Error, Sendable, Hashable, CustomStringConvertible {
    /// A human-readable message, e.g. "Expected ':' after key".
    public let message: String
    /// The offending UTF-16 range.
    public let range: Range<Int>
    /// 1-based line of `range.lowerBound`.
    public let line: Int
    /// 1-based column (UTF-16 units) of `range.lowerBound`.
    public let column: Int

    /// The UTF-16 offset of the error (`range.lowerBound`).
    public var offset: Int { range.lowerBound }

    public var description: String { "\(message) (line \(line), column \(column))" }

    public init(message: String, range: Range<Int>, line: Int, column: Int) {
        self.message = message
        self.range = range
        self.line = line
        self.column = column
    }

    /// Computes the line and column of `range` within `units`. `\r\n`, `\n`, `\r`, U+2028 and U+2029 end
    /// lines.
    init(message: String, range: Range<Int>, in units: [UInt16]) {
        var line = 1
        var lineStart = 0
        var index = 0
        let end = min(range.lowerBound, units.count)
        while index < end {
            let u = units[index]
            if u == 0x0D, index + 1 < end, units[index + 1] == 0x0A { index += 1 }
            if ShellScanner.isLineTerminator(u) {
                line += 1
                lineStart = index + 1
            }
            index += 1
        }
        self.init(message: message, range: range, line: line, column: range.lowerBound - lineStart + 1)
    }
}
