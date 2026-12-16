import SwiftUI

/// Lays its views out like words in a paragraph: left to right at their ideal sizes, wrapping onto a new line when the
/// next one doesn't fit. For chips and tokens (columns to export, tags, filters).
public struct FlowLayout: Layout {
    public var spacing: CGFloat
    public var lineSpacing: CGFloat

    @MainActor
    public init(spacing: CGFloat = Spacing.xs + Spacing.xxs, lineSpacing: CGFloat = Spacing.xs + Spacing.xxs) {
        self.spacing = spacing
        self.lineSpacing = lineSpacing
    }

    public func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let frames = Self.frames(
            for: sizes, width: proposal.width ?? .infinity, spacing: spacing, lineSpacing: lineSpacing)
        let width = frames.map(\.maxX).max() ?? 0
        let height = frames.map(\.maxY).max() ?? 0
        return CGSize(width: proposal.width.map { min($0, width) } ?? width, height: height)
    }

    public func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let frames = Self.frames(for: sizes, width: bounds.width, spacing: spacing, lineSpacing: lineSpacing)
        for (subview, frame) in zip(subviews, frames) {
            subview.place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), anchor: .topLeading,
                proposal: ProposedViewSize(frame.size))
        }
    }

    /// Where each item of `sizes` goes within `width`: lines fill left to right, and each line is as tall as its
    /// tallest item, with smaller items centred in it. An item wider than `width` gets a line of its own, narrowed to
    /// `width` (a label in it truncates).
    public static func frames(for sizes: [CGSize], width: CGFloat, spacing: CGFloat, lineSpacing: CGFloat) -> [CGRect] {
        let sizes = sizes.map { CGSize(width: min($0.width, width), height: $0.height) }
        var lines: [[Int]] = [[]]
        var x: CGFloat = 0
        for (index, size) in sizes.enumerated() {
            let needed = lines[lines.count - 1].isEmpty ? size.width : x + spacing + size.width
            if needed > width, !lines[lines.count - 1].isEmpty {
                lines.append([index])
                x = size.width
            } else {
                lines[lines.count - 1].append(index)
                x = needed
            }
        }
        var frames = Array(repeating: CGRect.zero, count: sizes.count)
        var y: CGFloat = 0
        for line in lines where !line.isEmpty {
            let height = line.map { sizes[$0].height }.max() ?? 0
            var x: CGFloat = 0
            for index in line {
                let size = sizes[index]
                frames[index] = CGRect(x: x, y: y + (height - size.height) / 2, width: size.width, height: size.height)
                x += size.width + spacing
            }
            y += height + lineSpacing
        }
        return frames
    }
}
