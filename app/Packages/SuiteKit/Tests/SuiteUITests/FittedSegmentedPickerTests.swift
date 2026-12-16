import AppKit
import SuiteTestSupport
import SwiftUI
import Testing

@testable import SuiteUI

private let sections = ["General", "Authentication", "TLS", "SSH", "Advanced", "Agents"]

/// Holds the selection and the options the way a model does, so the hosted picker can write them and a test can change
/// them.
@MainActor @Observable
private final class Selection {
    var value = "General"
    var options = sections
}

private struct Hosted: View {
    let selection: Selection
    var body: some View {
        FittedSegmentedPicker(
            "Section", selection: Binding(get: { selection.value }, set: { selection.value = $0 }),
            options: selection.options, accessibilityIdentifier: "test.section", label: { $0 })
    }
}

/// Lets SwiftUI apply a model change to the hosted view: two main run-loop turns, without blocking or spinning.
@MainActor
private func settle(_ host: NSView) async {
    for _ in 0..<2 {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let main = CFRunLoopGetMain()
            CFRunLoopPerformBlock(main, CFRunLoopMode.commonModes.rawValue) { continuation.resume() }
            CFRunLoopWakeUp(main)
        }
    }
    host.layoutSubtreeIfNeeded()
}

@MainActor
private func views<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
    view.subviews.flatMap { (($0 as? T).map { [$0] } ?? []) + views(type, in: $0) }
}

/// The pop-up menu in `host`, as VoiceOver finds it: the item it shows, and its frame in `host`. macOS 27 draws
/// SwiftUI's menu pickers without an `NSPopUpButton`.
@MainActor
private func popUpMenu(in host: NSView) -> (shown: String?, frame: CGRect)? {
    let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
    NSApplication.shared.accessibilitySetValue(true, forAttribute: enhanced)
    defer { NSApplication.shared.accessibilitySetValue(false, forAttribute: enhanced) }
    // By key: SwiftUI's elements answer these messages without declaring `NSAccessibilityProtocol`.
    func read(_ key: String, of object: NSObject) -> Any? {
        object.responds(to: Selector(key)) ? object.value(forKey: key) : nil
    }
    func search(_ object: NSObject) -> NSObject? {
        if read("accessibilityRole", of: object) as? String == NSAccessibility.Role.popUpButton.rawValue {
            return object
        }
        let children = read("accessibilityChildren", of: object) as? [Any] ?? []
        return children.lazy.compactMap { $0 as? NSObject }.compactMap(search).first
    }
    guard let window = host.window, let menu = search(host) else { return nil }
    let frame = read("accessibilityFrame", of: menu) as? NSRect ?? .zero
    return (read("accessibilityValue", of: menu) as? String, host.convert(window.convertFromScreen(frame), from: nil))
}

@MainActor
@Test("segments are as wide as their labels, so six sections fit where equal segments didn't")
func segmentsFitTheirLabels() throws {
    let host = snapshotHost(Hosted(selection: Selection()), size: CGSize(width: 560, height: 40), appearance: .light)
    let control = try #require(views(NSSegmentedControl.self, in: host).first)
    #expect(FittedSegmentedControl.labels(of: control) == sections)
    let equal = NSSegmentedControl(labels: sections, trackingMode: .selectOne, target: nil, action: nil)
    equal.segmentDistribution = .fillEqually
    // Equal segments wanted more than the 560 pt a 600 pt sheet has; fitted ones take what their labels need.
    #expect(equal.intrinsicContentSize.width > 560)
    #expect(control.frame.width == control.intrinsicContentSize.width)
    #expect(control.frame.width < 500)
    #expect(popUpMenu(in: host) == nil)
}

@MainActor
@Test("when even fitted segments don't fit, the sections are a pop-up menu that stays inside")
func narrowSpaceShowsAMenu() async throws {
    let selection = Selection()
    let host = snapshotHost(Hosted(selection: selection), size: CGSize(width: 200, height: 40), appearance: .light)
    #expect(views(NSSegmentedControl.self, in: host).isEmpty)
    // The menu shows a selection only when one of its items has it, so every section is in it.
    for section in sections {
        selection.value = section
        await settle(host)
        let menu = try #require(popUpMenu(in: host))
        #expect(menu.shown == section)
        #expect(menu.frame.width > 0 && menu.frame.minX >= 0 && menu.frame.maxX <= 200)
    }
}

@MainActor
@Test("choosing a segment sets the selection, and a new selection picks its segment")
func selectionGoesBothWays() async throws {
    let selection = Selection()
    let host = snapshotHost(Hosted(selection: selection), size: CGSize(width: 560, height: 40), appearance: .light)
    let control = try #require(views(NSSegmentedControl.self, in: host).first)
    #expect(control.selectedSegment == 0)

    control.selectedSegment = 3
    _ = control.sendAction(control.action, to: control.target)
    #expect(selection.value == "SSH")

    selection.value = "Agents"
    await settle(host)
    #expect(control.selectedSegment == 5)
    // A selection that isn't one of the options selects no segment.
    selection.value = "Elsewhere"
    await settle(host)
    #expect(control.selectedSegment == -1)
}

@MainActor
@Test("new options relabel the segments and refit them; labels too long for the space become a menu, and back")
func optionsChange() async throws {
    let selection = Selection()
    selection.options = ["General", "TLS", "SSH"]
    let host = snapshotHost(Hosted(selection: selection), size: CGSize(width: 560, height: 40), appearance: .light)
    let threeWide = try #require(views(NSSegmentedControl.self, in: host).first).frame.width

    selection.options = sections
    await settle(host)
    let six = try #require(views(NSSegmentedControl.self, in: host).first)
    #expect(FittedSegmentedControl.labels(of: six) == sections)
    #expect(six.frame.width == six.intrinsicContentSize.width && six.frame.width > threeWide)

    selection.options = sections.map { String(repeating: $0, count: 3) }
    selection.value = "TLSTLSTLS"
    await settle(host)
    #expect(views(NSSegmentedControl.self, in: host).isEmpty)
    #expect(popUpMenu(in: host)?.shown == "TLSTLSTLS")

    selection.options = sections
    await settle(host)
    #expect(views(NSSegmentedControl.self, in: host).first.map(FittedSegmentedControl.labels(of:)) == sections)
}

@MainActor
@Test("the control carries the title for VoiceOver and the identifier for UI tests, and follows `disabled`")
func accessibilityAndEnabled() throws {
    let host = snapshotHost(Hosted(selection: Selection()), size: CGSize(width: 560, height: 40), appearance: .light)
    let control = try #require(views(NSSegmentedControl.self, in: host).first)
    #expect(control.accessibilityLabel() == "Section")
    #expect(control.accessibilityIdentifier() == "test.section")
    #expect(control.isEnabled)

    let disabled = snapshotHost(
        Hosted(selection: Selection()).disabled(true), size: CGSize(width: 560, height: 40), appearance: .light)
    #expect(views(NSSegmentedControl.self, in: disabled).first?.isEnabled == false)
}

@Test(
    "SwiftUI's control sizes map to AppKit's",
    arguments: [
        (SwiftUI.ControlSize.mini, NSControl.ControlSize.mini), (.small, .small), (.regular, .regular),
        (.large, .large),
    ])
func controlSizes(swiftUI: SwiftUI.ControlSize, appKit: NSControl.ControlSize) {
    #expect(NSControl.ControlSize(swiftUI) == appKit)
}

@Test("extra large is AppKit's extra large on macOS 26, and large before")
func extraLargeControlSize() {
    if #available(macOS 26, *) {
        #expect(NSControl.ControlSize(.extraLarge) == .extraLarge)
    } else {
        #expect(NSControl.ControlSize(.extraLarge) == .large)
    }
}

@MainActor
@Test("a small control size makes small segments, with small text")
func smallSegments() throws {
    let view = Hosted(selection: Selection()).controlSize(.small)
    let host = snapshotHost(view, size: CGSize(width: 560, height: 40), appearance: .light)
    let control = try #require(views(NSSegmentedControl.self, in: host).first)
    #expect(control.controlSize == .small)
    #expect(control.font?.pointSize == NSFont.systemFontSize(for: .small))
}
