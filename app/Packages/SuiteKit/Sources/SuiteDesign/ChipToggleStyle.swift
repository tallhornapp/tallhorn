import SwiftUI

/// A toggle drawn as a small capsule badge, for picking several items from a set shown inline (columns to export,
/// tags): on is a soft tinted fill with tinted text, off is an outline only. The two differ in shape, not just color,
/// so they stay apart with Differentiate Without Color. Press it, or Space with keyboard focus, to switch it.
public struct ChipToggleStyle: ToggleStyle {
    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        ChipToggle(configuration: configuration)
    }
}

extension ToggleStyle where Self == ChipToggleStyle {
    /// A capsule badge: tinted when on, outlined when off.
    public static var chip: ChipToggleStyle { ChipToggleStyle() }
}

private struct ChipToggle: View {
    let configuration: ToggleStyleConfiguration
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            configuration.label
                .foregroundStyle(configuration.isOn ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .padding(.horizontal, Spacing.s + Spacing.xxs)
                .padding(.vertical, Spacing.xs - 1)
                .background {
                    Capsule().fill(configuration.isOn ? AnyShapeStyle(.tint.opacity(0.16)) : AnyShapeStyle(.clear))
                }
                .overlay {
                    Capsule().strokeBorder(
                        configuration.isOn ? AnyShapeStyle(.clear) : AnyShapeStyle(.separator), lineWidth: 1)
                }
                .contentShape(.capsule)
                .opacity(isEnabled ? 1 : 0.5)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(configuration.isOn ? [.isToggle, .isSelected] : .isToggle)
    }
}
