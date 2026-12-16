import AppKit
import MCPPolicy
import SuiteTestSupport
import SwiftUI
import Testing

@testable import MCPAppKitUI

@Test("the card floats over every app and Space without activating the app", .spec("MCP-23"))
func panelConfiguration() {
    let panel = ApprovalPanelController().makePanel()
    #expect(panel.styleMask.contains(.nonactivatingPanel))
    #expect(!panel.styleMask.contains(.titled) && !panel.styleMask.contains(.closable))  // borderless
    #expect(panel.isFloatingPanel && panel.level == .floating)
    #expect(panel.collectionBehavior.contains(.canJoinAllSpaces))
    #expect(panel.collectionBehavior.contains(.fullScreenAuxiliary))
    #expect(panel.becomesKeyOnlyIfNeeded && !panel.hidesOnDeactivate && !panel.canBecomeMain)
    // Borderless, yet it can take the keyboard when clicked into: Esc must reach it.
    #expect(panel.canBecomeKey)
    #expect(!panel.isOpaque && panel.backgroundColor == .clear && panel.hasShadow)
    #expect(panel.defaultButtonCell == nil)
}

@Test(
    "the card goes in the top-trailing corner, below where macOS shows banners, on any display", .spec("MCP-23"))
func panelPlacement() {
    let screen = NSRect(x: 0, y: 0, width: 1920, height: 1050)  // a visible frame: below the menu bar
    let size = NSSize(width: 420, height: 254)
    let margin = ApprovalPanelController.screenMargin
    let zone = ApprovalPanelController.bannerZoneHeight
    let origin = ApprovalPanelController.topTrailingOrigin(for: size, in: screen, layoutDirection: .leftToRight)
    #expect(origin == NSPoint(x: 1920 - 420 - margin, y: 1050 - zone - 254))
    // No banner (Bison's reminder, or one an agent posts to look like the card) can cover its title or ✕.
    let banners = NSRect(x: screen.maxX - 400, y: screen.maxY - zone, width: 400, height: zone)
    #expect(!NSRect(origin: origin, size: size).intersects(banners))
    #expect(
        ApprovalPanelController.topTrailingOrigin(for: size, in: screen, layoutDirection: .rightToLeft)
            == NSPoint(x: margin, y: 1050 - zone - 254))
    // A second display to the left, lower down.
    let second = NSRect(x: -1440, y: -200, width: 1440, height: 900)
    #expect(
        ApprovalPanelController.topTrailingOrigin(for: size, in: second, layoutDirection: .leftToRight)
            == NSPoint(x: -420 - margin, y: 700 - zone - 254))
}

@MainActor
@Test("Esc pressed on the borderless card reaches it and denies", .spec("MCP-21"))
func escapeKeyDenies() throws {
    let controller = ApprovalPanelController(icon: { NSImage(size: NSSize(width: 36, height: 36)) }, screen: { nil })
    var answers: [ConfirmationAnswer] = []
    let model = ApprovalPanelModel(request: deleteRequest, principal: unverifiedClient) { answers.append($0) }
    controller.show(model)
    let panel = try #require(controller.panel)
    panel.makeKey()  // as a click into it makes it
    let escape = try #require(
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber,
            context: nil, characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53))
    panel.sendEvent(escape)
    #expect(answers == [.deny])
    controller.dismiss()
}

@MainActor
@Test("the summary shows even with the detail rows: it carries the request's warnings", .spec("MCP-21"))
func summaryAlwaysShows() {
    let model = ApprovalPanelModel(request: deleteRequest, principal: unverifiedClient) { _ in }
    let view = ApprovalPanelView(model: model, icon: NSImage(), chrome: .material)
    let host = snapshotHost(view, size: NSHostingView(rootView: view).fittingSize, appearance: .light)
    // SwiftUI builds its accessibility tree once assistive technology asks for it, and its elements answer the
    // messages without declaring NSAccessibilityProtocol.
    let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
    NSApplication.shared.accessibilitySetValue(true, forAttribute: enhanced)
    defer { NSApplication.shared.accessibilitySetValue(false, forAttribute: enhanced) }
    func ask(_ object: NSObject, _ name: String) -> Any? {
        let selector = NSSelectorFromString(name)
        return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
    }
    func texts(_ object: NSObject, depth: Int = 0) -> [String] {
        guard depth < 40 else { return [] }
        let own = [ask(object, "accessibilityLabel"), ask(object, "accessibilityValue")].compactMap { $0 as? String }
        var children = (ask(object, "accessibilityChildren") as? [Any] ?? []).compactMap { $0 as? NSObject }
        if let view = object as? NSView { children += view.subviews }
        return own + children.flatMap { texts($0, depth: depth + 1) }
    }
    #expect(deleteRequest.subject != nil)  // a request with rows
    #expect(texts(host).contains { $0.contains(deleteRequest.summary) })
}

@Test("show sizes the card to its content; Esc, ⌘. and closing the window deny", .spec("MCP-21"))
func showAndDeny() throws {
    let controller = ApprovalPanelController(icon: { NSImage(size: NSSize(width: 48, height: 48)) }, screen: { nil })
    var answers: [ConfirmationAnswer] = []
    let configuration = ApprovalPanelConfiguration(windowTitle: "Agent Request")
    let model = ApprovalPanelModel(request: deleteRequest, principal: unverifiedClient, configuration: configuration) {
        answers.append($0)
    }
    controller.show(model)
    let panel = try #require(controller.panel)
    #expect(controller.isVisible && panel.title == "Agent Request")
    #expect(panel.contentView?.frame.width == ApprovalPanelView.width)
    #expect(panel.defaultButtonCell == nil)

    panel.cancelOperation(nil)
    #expect(answers == [.deny])

    let second = ApprovalPanelModel(request: insertRequest, principal: unverifiedClient) { answers.append($0) }
    controller.show(second)
    #expect(controller.panel === panel)  // reused
    #expect(controller.windowShouldClose(panel) == false)
    #expect(answers == [.deny, .deny])

    controller.dismiss()
    #expect(!controller.isVisible && panel.contentView == nil)
    panel.cancelOperation(nil)  // nothing is listening any more
    #expect(controller.windowShouldClose(panel) == false)
    #expect(answers.count == 2)
    controller.dismiss()
}

@Test("dismissing before anything was shown is harmless")
func dismissWithoutPanel() {
    let controller = ApprovalPanelController()
    controller.dismiss()
    #expect(controller.panel == nil && !controller.isVisible)
}

@Test("buttons carry VoiceOver hints; approving hints say what they allow")
func accessibilityHints() {
    #expect(ApprovalPanelView.hint(for: .deny) == "Refuses the request.")
    #expect(ApprovalPanelView.hint(for: .allowOnce) == "Lets the client run this operation once.")
    #expect(ApprovalPanelView.hint(for: .allowForSession) == ApprovalPanelView.hint(for: .allowTemporarily(.zero)))
}

@Test("tag tones map to semantic system colors")
func tagTones() {
    #expect(ConfirmationRequest.Tag.Tone.critical.color == .red)
    #expect(ConfirmationRequest.Tag.Tone.caution.color == .orange)
    #expect(ConfirmationRequest.Tag.Tone.positive.color == .green)
    #expect(ConfirmationRequest.Tag.Tone.neutral.color == .secondary)
    #expect(
        ConfirmationRequest.Tag.Tone.custom(red: 0, green: 0, blue: 1).color == .init(.sRGB, red: 0, green: 0, blue: 1))
}

@Test("the operation box fits short operations and caps long ones", .spec("MCP-21"))
func operationHeight() {
    let one = ApprovalPanelView.operationHeight(for: "find({})")
    let three = ApprovalPanelView.operationHeight(for: "a\nb\nc")
    #expect(one > 0 && three > one && three < ApprovalPanelView.operationMaxHeight)
    let long = String(repeating: "line\n", count: 200)
    #expect(ApprovalPanelView.operationHeight(for: long) == ApprovalPanelView.operationMaxHeight)
    #expect(ApprovalPanelView.operationHeight(for: long + long + long) == ApprovalPanelView.operationMaxHeight)
}

@Test("the card says how many more requests wait, in words")
func waitingText() {
    #expect(ApprovalPanelView.waitingText(1) == "1 more request waiting")
    #expect(ApprovalPanelView.waitingText(3) == "3 more requests waiting")
}
