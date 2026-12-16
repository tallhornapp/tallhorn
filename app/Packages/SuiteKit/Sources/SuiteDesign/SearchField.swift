import SwiftUI

/// A search or filter field: a leading symbol, the caller's text field, and a clear button, in the rounded shape macOS
/// gives search fields — a capsule on macOS 26, the classic rounded rectangle on macOS 15. Every search and filter
/// field in an app should use it, so they all look alike.
///
/// The caller passes its own `TextField`, so focus, key handling, the accessibility label and the identifier stay on
/// the field itself (an identifier on this container would leak to everything inside it). The field gets the plain
/// style here; the box draws the bezel and, while the field has focus, the focus ring.
public struct SearchField<Field: View>: View {
    @Binding private var text: String
    private let systemImage: String
    private let clearLabel: String
    private let clearIdentifier: String?
    private let style: ChromeStyle
    private let field: Field
    @FocusState private var isFocused: Bool

    /// - Parameters:
    ///   - systemImage: `magnifyingglass` for searching; a filter symbol for narrowing a list in place.
    ///   - clearLabel: the clear button's tooltip and accessibility label, e.g. "Clear Filter".
    ///   - clearIdentifier: an accessibility identifier for the clear button, for UI tests.
    ///   - style: `.automatic` follows the running OS; the explicit cases let snapshot tests draw both shapes.
    public init(
        text: Binding<String>, systemImage: String = "magnifyingglass", clearLabel: String,
        clearIdentifier: String? = nil, style: ChromeStyle = .automatic, @ViewBuilder field: () -> Field
    ) {
        _text = text
        self.systemImage = systemImage
        self.clearLabel = clearLabel
        self.clearIdentifier = clearIdentifier
        self.style = style
        self.field = field()
    }

    /// The bezel: a capsule on macOS 26 (as the system draws search fields there), a rounded rectangle before.
    public static func shape(for style: ChromeStyle) -> AnyShape {
        style.resolvesToGlass ? AnyShape(Capsule()) : AnyShape(RoundedRectangle(cornerRadius: Radius.field))
    }

    public var body: some View {
        let shape = Self.shape(for: style)
        HStack(spacing: Spacing.xs) {
            Image(systemName: systemImage)
                .foregroundStyle(text.isEmpty ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint))
                .accessibilityHidden(true)
            field
                .textFieldStyle(.plain)
                .focused($isFocused)
            if !text.isEmpty {
                clearButton
            }
        }
        .padding(.leading, Spacing.s)
        .padding(.trailing, Spacing.s - Spacing.xxs)
        .padding(.vertical, Spacing.xs)
        .background(Color(nsColor: .textBackgroundColor), in: shape)
        .overlay {
            shape.stroke(
                isFocused ? AnyShapeStyle(Color.accentColor.opacity(0.6)) : AnyShapeStyle(.separator),
                lineWidth: isFocused ? 2.5 : 1)
        }
    }

    private var clearButton: some View {
        let button = Button {
            text = ""
        } label: {
            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .help(clearLabel)
        .accessibilityLabel(clearLabel)
        return Group {
            if let clearIdentifier {
                button.accessibilityIdentifier(clearIdentifier)
            } else {
                button
            }
        }
    }
}
