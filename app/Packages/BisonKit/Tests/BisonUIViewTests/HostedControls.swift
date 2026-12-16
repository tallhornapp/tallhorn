import AppKit
import Foundation
import SuiteTestSupport
import SwiftUI
import Testing

// Driving hosted SwiftUI views as a user does, for tests that check what a control does rather than how it looks:
// find controls the way VoiceOver does (by accessibility identifier or label) and press them, type into fields, pick
// from pop-up menus, or right-click and choose from a context menu.

// MARK: - Hosting

/// Windows of `hostView`, kept for the test process (as `snapshotHost` keeps its own).
@MainActor private var hostWindows: [NSWindow] = []

/// Hosts `view` in a real window that's never shown, as `snapshotHost` does, and waits for it to render.
///
/// Unlike `snapshotHost`, it never spins the run loop: a nested run inside a main-actor job holds back every other
/// main-actor job meanwhile (the main queue isn't serviced in it), and the tests here host and update views often.
@MainActor
func hostView(_ view: some View, size: CGSize, appearance: SnapshotAppearance = .light) async -> NSView {
    let host = NSHostingView(
        rootView: view.frame(width: size.width, height: size.height).background(Color(nsColor: .windowBackgroundColor)))
    host.frame = CGRect(origin: .zero, size: size)
    let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.appearance = appearance.nsAppearance
    window.contentView = host
    host.appearance = appearance.nsAppearance
    window.layoutIfNeeded()
    hostWindows.append(window)
    await settle(host)
    return host
}

/// Lets a hosted view catch up with its model before its controls are read or pressed again: waits, without blocking
/// the main thread, for the main run loop to go around twice (SwiftUI applies updates, and presents sheets, there).
@MainActor
func settle(_ host: NSView) async {
    for _ in 0..<2 {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let main = CFRunLoopGetMain()
            CFRunLoopPerformBlock(main, CFRunLoopMode.commonModes.rawValue) { continuation.resume() }
            CFRunLoopWakeUp(main)
        }
    }
    host.layoutSubtreeIfNeeded()
}

/// The accessibility messages these tests send. SwiftUI's elements answer them without declaring
/// `NSAccessibilityProtocol`, so they go through this @objc protocol (and only to elements that answer them).
@objc private protocol AccessibilityMessages {
    func accessibilityChildren() -> [Any]?
    func accessibilityIdentifier() -> String
    func accessibilityLabel() -> String?
    func accessibilityTitle() -> Any?
    func accessibilityRole() -> String?
    func accessibilityValue() -> Any?
    func accessibilityHelp() -> String?
    func accessibilityFrame() -> NSRect
    func isAccessibilityEnabled() -> Bool
    func accessibilityPerformPress() -> Bool
}

/// One element of a hosted view's accessibility tree.
@MainActor
private struct AccessibilityNode {
    let object: NSObject

    private var messages: any AccessibilityMessages { unsafeBitCast(object, to: (any AccessibilityMessages).self) }

    private func answers(_ selector: Selector) -> Bool { object.responds(to: selector) }

    /// Its accessibility children: what VoiceOver goes through.
    var spokenChildren: [NSObject] {
        guard answers(#selector(AccessibilityMessages.accessibilityChildren)) else { return [] }
        return (messages.accessibilityChildren() ?? []).compactMap { $0 as? NSObject }
    }

    /// Its accessibility children and, for a view, its subviews too: a table or outline view (a SwiftUI `List`) in a
    /// window that's never on screen reports no rows, though its row views are there.
    var children: [NSObject] { spokenChildren + ((object as? NSView)?.subviews ?? []) }

    var identifier: String {
        answers(#selector(AccessibilityMessages.accessibilityIdentifier)) ? messages.accessibilityIdentifier() : ""
    }

    /// Its label or, for a control named by its title (a `Menu`), the title.
    var label: String {
        let label = answers(#selector(AccessibilityMessages.accessibilityLabel)) ? messages.accessibilityLabel() : nil
        if let label, !label.isEmpty { return label }
        guard answers(#selector(AccessibilityMessages.accessibilityTitle)) else { return "" }
        let title = messages.accessibilityTitle()
        return (title as? NSAttributedString)?.string ?? title as? String ?? ""
    }

    var role: String {
        answers(#selector(AccessibilityMessages.accessibilityRole)) ? messages.accessibilityRole() ?? "" : ""
    }

    var value: String? {
        guard answers(#selector(AccessibilityMessages.accessibilityValue)) else { return nil }
        return messages.accessibilityValue().map { "\($0)" }
    }

    /// The tooltip (`.help`), as VoiceOver reads it on request.
    var help: String? {
        answers(#selector(AccessibilityMessages.accessibilityHelp)) ? messages.accessibilityHelp() : nil
    }

    /// In screen coordinates, as accessibility reports frames.
    var screenFrame: NSRect? {
        answers(#selector(AccessibilityMessages.accessibilityFrame)) ? messages.accessibilityFrame() : nil
    }

    var isEnabled: Bool {
        answers(#selector(AccessibilityMessages.isAccessibilityEnabled)) ? messages.isAccessibilityEnabled() : false
    }

    func press() -> Bool {
        answers(#selector(AccessibilityMessages.accessibilityPerformPress)) && messages.accessibilityPerformPress()
    }
}

/// One control or region in a hosted view, as VoiceOver reads it.
struct HostedElement: CustomStringConvertible {
    let identifier: String
    let label: String
    let role: String
    let value: String?
    let isEnabled: Bool
    /// In the host's coordinates (top-left origin).
    let frame: CGRect
    /// The tooltip (`.help`).
    var help: String? = nil

    /// What's read out: the label, or for text without one (static text, fields), its value.
    var text: String { label.isEmpty ? value ?? "" : label }

    var description: String { "\(role) “\(text)” [\(identifier)]\(isEnabled ? "" : " disabled")" }
}

/// What VoiceOver finds in `host` (hosted by `hostView` or `snapshotHost`), in tree order.
///
/// SwiftUI only builds a view's accessibility tree once an assistive app asks for it. These helpers ask as one does
/// (the application's `AXEnhancedUserInterface`), and only for the duration of the call: on the main actor and without
/// suspending, so no other test ever renders with it on.
///
/// It also finds the AppKit views underneath, those hidden from VoiceOver included (a spinner's). `spokenOnly` leaves
/// them out, to check that something isn't read out.
@MainActor
func hostedElements(in host: NSView, spokenOnly: Bool = false) -> [HostedElement] {
    withAccessibilityTree(of: host, spokenOnly: spokenOnly) { nodes in
        nodes.map {
            HostedElement(
                identifier: $0.identifier, label: $0.label, role: $0.role, value: $0.value, isEnabled: $0.isEnabled,
                frame: $0.screenFrame.map { hostFrame($0, in: host) } ?? .zero, help: $0.help)
        }
    }
}

/// The first element with this identifier in `host`, if any.
@MainActor
func hostedElement(_ identifier: String, in host: NSView) -> HostedElement? {
    hostedElements(in: host).first { $0.identifier == identifier }
}

/// Whether `host` shows this text (a label, or the value of static text).
@MainActor
func shows(_ text: String, in host: NSView) -> Bool {
    hostedElements(in: host).contains { $0.text == text }
}

/// Presses the enabled control with this accessibility identifier in `host`, as VoiceOver's "press" does, and records
/// an issue when there's no such control. Returns whether it was pressed.
@MainActor
@discardableResult
func press(_ identifier: String, in host: NSView, sourceLocation: SourceLocation = #_sourceLocation) -> Bool {
    press(in: host, matching: "identifier \(identifier)", sourceLocation: sourceLocation) {
        $0.identifier == identifier
    }
}

/// Presses the enabled button (or checkbox, disclosure triangle) labelled `label` in `host`, for controls without an
/// identifier. Returns whether it was pressed. Segments are chosen with `selectSegment`.
@MainActor
@discardableResult
func press(label: String, in host: NSView, sourceLocation: SourceLocation = #_sourceLocation) -> Bool {
    let pressable: Set<NSAccessibility.Role> = [.button, .checkBox, .disclosureTriangle]
    return press(in: host, matching: "label \(label)", sourceLocation: sourceLocation) {
        $0.label == label && pressable.contains(NSAccessibility.Role(rawValue: $0.role))
    }
}

/// Chooses the segment labelled `label` of a segmented control (a segmented `Picker`) in `host`, as clicking it does.
///
/// Not through accessibility: a segment's press runs AppKit's click tracking, which asks the window server for
/// events. From then on the process receives them, and each wakes the main run loop with a stop, which can end the
/// test run's own loop (the process then exits with tests still running).
@MainActor
@discardableResult
func selectSegment(_ label: String, in host: NSView, sourceLocation: SourceLocation = #_sourceLocation) -> Bool {
    func search(_ view: NSView) -> (NSSegmentedControl, Int)? {
        if let control = view as? NSSegmentedControl,
            let index = (0..<control.segmentCount).first(where: { control.label(forSegment: $0) == label })
        {
            return (control, index)
        }
        return view.subviews.lazy.compactMap(search).first
    }
    guard let (control, index) = search(host), control.isEnabled(forSegment: index) else {
        Issue.record("No enabled segment “\(label)”", sourceLocation: sourceLocation)
        return false
    }
    control.selectedSegment = index
    return control.sendAction(control.action, to: control.target)
}

/// Turns the switch with this accessibility identifier (a `Toggle` in a grouped `Form`) on or off in `host`, as clicking
/// it does: the AppKit switch there changes and sends its action.
///
/// Not through accessibility: a press on a grouped form's switch answers that it failed, though on macOS 27 the switch
/// turns all the same.
@MainActor
@discardableResult
func turnSwitch(
    _ identifier: String, on isOn: Bool, in host: NSView, sourceLocation: SourceLocation = #_sourceLocation
) -> Bool {
    func switches(_ view: NSView) -> [NSSwitch] {
        (view as? NSSwitch).map { [$0] } ?? view.subviews.flatMap(switches)
    }
    // The identifier is on SwiftUI's element; the switch is the AppKit view drawn inside it.
    guard let element = hostedElement(identifier, in: host),
        let control = switches(host).first(where: { view in
            let frame = view.convert(view.bounds, to: host)
            return element.frame.contains(CGPoint(x: frame.midX, y: frame.midY))
        }), control.isEnabled
    else {
        Issue.record("No enabled switch \(identifier)", sourceLocation: sourceLocation)
        return false
    }
    control.state = isOn ? .on : .off
    return control.sendAction(control.action, to: control.target)
}

/// Ends typing in a field with Return, as the keyboard does: the field commits and submits (SwiftUI's `onSubmit`).
@MainActor
func submit(_ editor: NSTextView?) {
    editor?.doCommand(by: #selector(NSResponder.insertNewline(_:)))
}

@MainActor
private func press(
    in host: NSView, matching description: String, sourceLocation: SourceLocation,
    _ matches: (AccessibilityNode) -> Bool
) -> Bool {
    let pressed = withAccessibilityTree(of: host) { nodes -> Bool? in
        nodes.first { matches($0) && $0.isEnabled }.map { $0.press() }
    }
    guard let pressed else {
        let found = hostedElements(in: host).map(\.description).joined(separator: "\n")
        Issue.record("No enabled control with \(description). Found:\n\(found)", sourceLocation: sourceLocation)
        return false
    }
    return pressed
}

/// Waits for a fake's state (which Observation can't watch, unlike a model's: use `waitUntil` for those) by yielding,
/// and gives up when the test is cancelled (its time limit), so a state that never comes can't keep the run spinning.
@MainActor
func yieldUntil(_ condition: () -> Bool) async {
    while !condition() && !Task.isCancelled { await Task.yield() }
}

@MainActor
private func withAccessibilityTree<T>(
    of host: NSView, spokenOnly: Bool = false, _ body: ([AccessibilityNode]) -> T
) -> T {
    let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
    NSApplication.shared.accessibilitySetValue(true, forAttribute: enhanced)
    defer { NSApplication.shared.accessibilitySetValue(false, forAttribute: enhanced) }
    // Elements are reached both as accessibility children and through their views: each is listed once.
    var seen: Set<ObjectIdentifier> = []
    var nodes: [AccessibilityNode] = []
    func visit(_ object: NSObject) {
        guard seen.insert(ObjectIdentifier(object)).inserted else { return }
        let node = AccessibilityNode(object: object)
        nodes.append(node)
        (spokenOnly ? node.spokenChildren : node.children).forEach(visit)
    }
    visit(host)
    return body(nodes)
}

/// A screen rectangle in `host`'s coordinates, top-left origin.
@MainActor
private func hostFrame(_ screen: NSRect, in host: NSView) -> CGRect {
    guard let window = host.window else { return .zero }
    let local = host.convert(window.convertFromScreen(screen), from: nil)
    return host.isFlipped
        ? local : CGRect(x: local.minX, y: host.bounds.height - local.maxY, width: local.width, height: local.height)
}

// MARK: - Typing

/// Types `text` at the end of the text field or view with this identifier, as the keyboard does: the field takes focus
/// first (as a click in it gives it, and SwiftUI sees), then the text is inserted. Returns the text view that took the
/// typing (a field's editor), or nil, recording an issue, when there's no such input.
@MainActor
@discardableResult
func typeText(
    _ text: String, into identifier: String, in host: NSView, sourceLocation: SourceLocation = #_sourceLocation
)
    -> NSTextView?
{
    typeText(text, in: host, input: "identifier \(identifier)", sourceLocation: sourceLocation) {
        $0.first { $0.identifier == identifier }
    }
}

/// Types `text` into the `index`th text field in `host`, top to bottom (for fields without an identifier, like each of
/// a form's repeated rows; a form labels its fields with separate text).
@MainActor
@discardableResult
func typeText(
    _ text: String, intoTextFieldAt index: Int, in host: NSView, sourceLocation: SourceLocation = #_sourceLocation
) -> NSTextView? {
    typeText(text, in: host, input: "text field #\(index)", sourceLocation: sourceLocation) { nodes in
        let fields = nodes.filter { $0.role == NSAccessibility.Role.textField.rawValue }
        return fields.indices.contains(index) ? fields[index] : nil
    }
}

@MainActor
private func typeText(
    _ text: String, in host: NSView, input description: String, sourceLocation: SourceLocation,
    find: ([AccessibilityNode]) -> AccessibilityNode?
) -> NSTextView? {
    guard let window = host.window, let content = window.contentView else { return nil }
    let input = withAccessibilityTree(of: host) { nodes -> NSView? in
        guard let node = find(nodes) else { return nil }
        if let view = node.object as? NSView { return view }
        // A SwiftUI element for a text field: the field is the AppKit view where it's drawn.
        guard let frame = node.screenFrame else { return nil }
        let center = window.convertFromScreen(frame)
        var view = content.hitTest(
            content.superview?.convert(CGPoint(x: center.midX, y: center.midY), from: nil) ?? .zero)
        while let current = view, !(current is NSTextField || current is NSTextView) { view = current.superview }
        return view
    }
    if let input { window.makeFirstResponder(input) }
    let editor = window.firstResponder as? NSTextView
    guard input != nil, let editor else {
        Issue.record("No text input with \(description) took focus to type into", sourceLocation: sourceLocation)
        return nil
    }
    let end = NSRange(location: (editor.string as NSString).length, length: 0)
    editor.setSelectedRange(end)
    editor.insertText(text, replacementRange: end)
    return editor
}

// MARK: - Pop-up menus

/// The pop-up buttons (SwiftUI `Picker`s in the menu style) in `host`, each with the chosen item as its value.
///
/// Read, never opened: macOS 27 draws them without an `NSPopUpButton`, so their menu exists only once it's open, and
/// opening it starts the click tracking `selectSegment` avoids. Set the model and check the value instead: a picker
/// shows a value only when one of its items has it.
@MainActor
func popUps(in host: NSView) -> [HostedElement] {
    hostedElements(in: host).filter { $0.role == NSAccessibility.Role.popUpButton.rawValue }
}

// MARK: - Sheets and popovers

/// The app's windows now, to find what a view presents later (`presented(containing:since:)`).
@MainActor
func openWindows() -> [NSWindow] { NSApplication.shared.windows }

/// The content of a sheet presented since `before` (from `openWindows()`) with an element `identifier` in it and, when
/// given, text containing `text`. A sheet of a window that's never on screen gets a window of its own (never shown
/// either) instead of being attached to it, so nothing ties it to the window it's for: tests running meanwhile present
/// sheets too, and `text` (a name only this test uses) tells this test's apart.
@MainActor
func presented(containing identifier: String, showing text: String? = nil, since before: [NSWindow]) -> NSView? {
    let earlier = Set(before.map(ObjectIdentifier.init))
    return openWindows().reversed().filter { !earlier.contains(ObjectIdentifier($0)) }.compactMap(\.contentView)
        .first { content in
            let elements = hostedElements(in: content)
            func shows(_ text: String) -> Bool {
                elements.contains { $0.label.contains(text) || $0.value?.contains(text) == true }
            }
            return elements.contains { $0.identifier == identifier } && (text.map(shows) ?? true)
        }
}

// MARK: - Context menus

/// The context menu a right-click at `point` (in `host`, top-left origin) opens: the menu of the deepest view there
/// that has one, as AppKit looks for it.
@MainActor
func contextMenu(in host: NSView, at point: CGPoint) -> NSMenu? {
    guard let window = host.window, let content = window.contentView else { return nil }
    let local = host.isFlipped ? point : CGPoint(x: point.x, y: host.bounds.height - point.y)
    let location = host.convert(local, to: nil)
    guard
        let event = NSEvent.mouseEvent(
            with: .rightMouseDown, location: location, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
    else { return nil }
    var view = content.hitTest(content.superview?.convert(location, from: nil) ?? location)
    while let current = view {
        if let menu = current.menu(for: event) { return menu }
        view = current.superview
    }
    return nil
}

/// A right-click on a row whose context menu is `content`: views made to be menu content (a connection's menu, the New
/// menu's items) are tested as the menu people open.
@MainActor
func contextMenu(with content: some View) async -> NSMenu? {
    let row = Text(verbatim: "Row").frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(.rect)
        .contextMenu { content }
    let host = await hostView(row, size: CGSize(width: 220, height: 40))
    return contextMenu(in: host, at: CGPoint(x: 110, y: 20))
}

/// The context menu of the first element showing `text` (a table row's cell, say): a right-click in its middle.
@MainActor
func contextMenu(onText text: String, in host: NSView, sourceLocation: SourceLocation = #_sourceLocation) -> NSMenu? {
    guard let element = hostedElements(in: host).first(where: { $0.text == text }) else {
        Issue.record("Nothing shows “\(text)” to right-click", sourceLocation: sourceLocation)
        return nil
    }
    return contextMenu(in: host, at: CGPoint(x: element.frame.midX, y: element.frame.midY))
}

/// The context menu of the element with this identifier: a right-click in its middle.
@MainActor
func contextMenu(on identifier: String, in host: NSView, sourceLocation: SourceLocation = #_sourceLocation)
    -> NSMenu?
{
    guard let element = hostedElement(identifier, in: host) else {
        Issue.record("No element \(identifier) to right-click", sourceLocation: sourceLocation)
        return nil
    }
    return contextMenu(in: host, at: CGPoint(x: element.frame.midX, y: element.frame.midY))
}

/// The titles of `menu`'s items, without separators.
@MainActor
func titles(of menu: NSMenu?) -> [String] {
    menu?.items.filter { !$0.isSeparatorItem }.map(\.title) ?? []
}

/// Chooses the enabled item titled `title` in `menu`, as clicking it does, and records an issue when there's none.
@MainActor
@discardableResult
func choose(_ title: String, in menu: NSMenu?, sourceLocation: SourceLocation = #_sourceLocation) -> Bool {
    guard let menu, let index = menu.items.firstIndex(where: { $0.title == title && $0.isEnabled }) else {
        Issue.record("No enabled “\(title)” in \(titles(of: menu))", sourceLocation: sourceLocation)
        return false
    }
    menu.performActionForItem(at: index)
    return true
}
