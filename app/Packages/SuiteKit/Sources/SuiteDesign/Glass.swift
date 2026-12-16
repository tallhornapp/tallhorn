import SwiftUI

/// How floating chrome is rendered. `.automatic` picks Liquid Glass on macOS 26+ and a material
/// on macOS 15; the explicit cases exist so snapshot tests can render both paths on any OS.
public enum ChromeStyle: Sendable {
    case automatic, glass, material

    public var resolvesToGlass: Bool {
        switch self {
        case .glass: true
        case .material: false
        case .automatic:
            if #available(macOS 26, *) { true } else { false }
        }
    }
}

/// A floating capsule of controls over content (e.g. "Load more", a run HUD).
/// Glass is for this functional layer only — never for rows, cells, cards or editors.
public struct FloatingBar<Content: View>: View {
    private let style: ChromeStyle
    private let content: Content

    public init(style: ChromeStyle = .automatic, @ViewBuilder content: () -> Content) {
        self.style = style
        self.content = content()
    }

    public var body: some View {
        let row = HStack(spacing: Spacing.s) { content }
            .padding(.horizontal, Spacing.m)
            .padding(.vertical, Spacing.xs + 2)
        if style.resolvesToGlass, #available(macOS 26, *) {
            GlassEffectContainer(spacing: Spacing.s) {
                row.glassEffect(.regular.interactive(), in: .capsule)
            }
        } else {
            row
                .background(.regularMaterial, in: .capsule)
                .overlay(Capsule().strokeBorder(.separator, lineWidth: 0.5))
                .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
        }
    }
}

extension View {
    /// The single prominent (tinted) action in a context: glass-prominent on macOS 26+,
    /// bordered-prominent before.
    @ViewBuilder
    public func prominentActionStyle(_ style: ChromeStyle = .automatic) -> some View {
        if style.resolvesToGlass, #available(macOS 26, *) {
            buttonStyle(.glassProminent)
        } else {
            buttonStyle(.borderedProminent)
        }
    }
}

extension View {
    /// The background of a floating card that sits over other apps, like a notification: Liquid Glass on macOS 26+, a
    /// regular material with a hairline edge before. For floating panels only, never for content inside a window.
    @ViewBuilder
    public func floatingCardBackground(cornerRadius: CGFloat, style: ChromeStyle = .automatic) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if style.resolvesToGlass, #available(macOS 26, *) {
            glassEffect(.regular, in: shape)
        } else {
            background(.regularMaterial, in: shape)
                .overlay { shape.strokeBorder(.separator, lineWidth: 0.5) }
        }
    }
}
