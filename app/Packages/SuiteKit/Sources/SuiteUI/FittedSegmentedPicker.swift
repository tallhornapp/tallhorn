import AppKit
import SwiftUI

/// A segmented control that switches between a view's sections, each segment as wide as its own label.
///
/// SwiftUI's segmented `Picker` makes every segment as wide as the widest label, and whether it then squeezes into a
/// narrower space depends on the macOS release: where it doesn't, its width widens the container, and a fixed-width
/// sheet's content runs off both its edges. Sized to their labels, segments need far less room (six section names:
/// 414 pt instead of 654). This control is always its natural width and never widens its container: when its
/// segments don't fit (a long translation), it shows a pop-up menu instead.
public struct FittedSegmentedPicker<Value: Hashable>: View {
    private let title: String
    private let options: [Value]
    private let label: (Value) -> String
    @Binding private var selection: Value
    private let accessibilityIdentifier: String?

    /// - Parameters:
    ///   - title: what the control chooses ("Section"). VoiceOver reads it; it's never shown.
    ///   - options: the segments, in order.
    ///   - accessibilityIdentifier: put on the segmented control or the menu itself, for UI tests.
    ///   - label: an option's segment title.
    public init(
        _ title: String, selection: Binding<Value>, options: [Value], accessibilityIdentifier: String? = nil,
        label: @escaping (Value) -> String
    ) {
        self.title = title
        _selection = selection
        self.options = options
        self.accessibilityIdentifier = accessibilityIdentifier
        self.label = label
    }

    public var body: some View {
        ViewThatFits(in: .horizontal) {
            // The selection is read here, in `body`, so a new one redraws the segments.
            FittedSegmentedControl(
                title: title, labels: options.map(label), selectedIndex: options.firstIndex(of: selection) ?? -1,
                accessibilityIdentifier: accessibilityIdentifier, select: select)
            menu
        }
    }

    private func select(_ index: Int) {
        if options.indices.contains(index) { selection = options[index] }
    }

    @ViewBuilder private var menu: some View {
        let picker = Picker(title, selection: $selection) {
            ForEach(options, id: \.self) { Text(label($0)).tag($0) }
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .fixedSize()
        if let accessibilityIdentifier {
            picker.accessibilityIdentifier(accessibilityIdentifier)
        } else {
            picker
        }
    }
}

/// The AppKit control behind `FittedSegmentedPicker`: SwiftUI's segmented picker can't size segments to their labels.
/// Always its intrinsic size, so `ViewThatFits` sees the width it really needs.
struct FittedSegmentedControl: NSViewRepresentable {
    let title: String
    let labels: [String]
    let selectedIndex: Int
    let accessibilityIdentifier: String?
    let select: (Int) -> Void

    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl(
            labels: labels, trackingMode: .selectOne, target: context.coordinator,
            action: #selector(Coordinator.segmentChanged(_:)))
        control.segmentDistribution = .fit
        return control
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.parent = self
        if Self.labels(of: control) != labels {
            control.segmentCount = labels.count
            for (index, label) in labels.enumerated() { control.setLabel(label, forSegment: index) }
        }
        control.selectedSegment = selectedIndex
        let size = NSControl.ControlSize(context.environment.controlSize)
        control.controlSize = size
        // The control keeps its font when its size changes: a small control would otherwise draw regular text.
        control.font = .systemFont(ofSize: NSFont.systemFontSize(for: size))
        control.isEnabled = context.environment.isEnabled
        control.setAccessibilityLabel(title)
        control.setAccessibilityIdentifier(accessibilityIdentifier)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSSegmentedControl, context: Context) -> CGSize? {
        nsView.intrinsicContentSize
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    static func labels(of control: NSSegmentedControl) -> [String] {
        (0..<control.segmentCount).map { control.label(forSegment: $0) ?? "" }
    }

    final class Coordinator: NSObject {
        var parent: FittedSegmentedControl

        init(_ parent: FittedSegmentedControl) { self.parent = parent }

        @objc func segmentChanged(_ sender: NSSegmentedControl) { parent.select(sender.selectedSegment) }
    }
}

extension NSControl.ControlSize {
    /// The AppKit size for SwiftUI's `controlSize`; extra large is large before macOS 26.
    init(_ size: SwiftUI.ControlSize) {
        switch size {
        case .mini: self = .mini
        case .small: self = .small
        case .large: self = .large
        case .extraLarge:
            if #available(macOS 26, *) { self = .extraLarge } else { self = .large }
        default: self = .regular
        }
    }
}
