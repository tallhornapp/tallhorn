import AppKit
import SwiftUI

/// Shows and hides the approval UI for one model at a time. The presenter talks to this protocol so
/// tests can answer prompts without windows.
public protocol ApprovalPanelHost: AnyObject {
    func show(_ model: ApprovalPanelModel)
    func dismiss()
}

/// The floating card. Esc and ⌘. (`cancelOperation`) deny.
final class ApprovalPanel: NSPanel {
    var onCancel: (() -> Void)?

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }

    // Borderless windows can't become key by default; this one may, when the user clicks into it (Esc, Tab, selecting
    // the operation text). `becomesKeyOnlyIfNeeded` still keeps it from taking focus when it appears.
    override var canBecomeKey: Bool { true }

    // An approval panel is never the main window, so it can't take over the app's menus.
    override var canBecomeMain: Bool { false }
}

/// Hosts `ApprovalPanelView` as a notification-like card: a borderless, non-activating `NSPanel` that floats over other
/// apps' windows, on every Space and over full-screen windows, in the top-trailing corner of the screen the user is
/// working on, just below where banners appear.
///
/// The card never steals focus: it is ordered front without activating the app and becomes key only when the user
/// clicks into something that needs the keyboard. It can be dragged anywhere by its background.
public final class ApprovalPanelController: NSObject, ApprovalPanelHost, NSWindowDelegate {
    /// The gap between the card and the screen's trailing edge, as notifications keep.
    static let screenMargin: CGFloat = 16
    /// The top of the corner where macOS shows notification banners (with their action buttons). The card goes below
    /// it: a banner draws above floating windows, so one there (Bison's reminder, or a banner an agent posts to pass
    /// itself off as the card) would cover the card's title, requester and ✕.
    static let bannerZoneHeight: CGFloat = 120

    private let icon: () -> NSImage
    private let screen: @MainActor () -> NSScreen?
    private(set) var panel: ApprovalPanel?
    private var model: ApprovalPanelModel?

    /// - Parameters:
    ///   - icon: the image in the card's header; defaults to the app icon, like a notification.
    ///   - screen: where the card goes; defaults to the screen under the pointer, where the user is working.
    public init(
        icon: @escaping () -> NSImage = { NSApplication.shared.applicationIconImage },
        screen: @escaping @MainActor () -> NSScreen? = { ApprovalPanelController.screenUnderPointer() }
    ) {
        self.icon = icon
        self.screen = screen
    }

    /// Whether a panel is on screen.
    public var isVisible: Bool { panel?.isVisible == true }

    public func show(_ model: ApprovalPanelModel) {
        let isNew = panel?.isVisible != true
        let panel = self.panel ?? makePanel()
        self.panel = panel
        self.model = model
        // Borderless windows show no title, but VoiceOver and the Window menu still read it.
        panel.title = model.configuration.windowTitle
        panel.onCancel = { [weak model] in model?.choose(.deny) }
        let host = NSHostingView(rootView: ApprovalPanelView(model: model, icon: icon()))
        panel.contentView = host
        let size = host.fittingSize
        let frame = NSRect(
            origin: Self.topTrailingOrigin(for: size, in: screen()?.visibleFrame ?? panel.frame), size: size)
        panel.setFrame(frame, display: false)
        panel.invalidateShadow()
        if isNew, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            // Slides in from the trailing edge, as a notification does.
            panel.alphaValue = 0
            panel.setFrame(frame.offsetBy(dx: 24, dy: 0), display: false)
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.25
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1
                panel.animator().setFrame(frame, display: true)
            }
        } else {
            panel.alphaValue = 1
            panel.orderFrontRegardless()
        }
    }

    public func dismiss() {
        model = nil
        guard let panel else { return }
        panel.onCancel = nil
        panel.orderOut(nil)
        panel.contentView = nil
    }

    /// A request to close the window denies; the presenter then dismisses the panel. (Borderless, the card has no
    /// window close button, and ⌘W doesn't reach it: its ✕ is Deny.)
    public func windowShouldClose(_ sender: NSWindow) -> Bool {
        model?.choose(.deny)
        return false
    }

    /// The origin that puts a card of `size` in the trailing corner of `visibleFrame` (below the menu bar, clear of the
    /// Dock) just under the banner zone, `screenMargin` from the trailing edge; the leading corner in right-to-left
    /// languages.
    static func topTrailingOrigin(
        for size: NSSize, in visibleFrame: NSRect,
        layoutDirection: NSUserInterfaceLayoutDirection = NSApplication.shared.userInterfaceLayoutDirection
    ) -> NSPoint {
        let x =
            layoutDirection == .rightToLeft
            ? visibleFrame.minX + screenMargin : visibleFrame.maxX - size.width - screenMargin
        return NSPoint(x: x, y: visibleFrame.maxY - bannerZoneHeight - size.height)
    }

    /// The screen under the pointer, else the one with the key window.
    public static func screenUnderPointer() -> NSScreen? {
        let pointer = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(pointer, $0.frame, false) } ?? NSScreen.main
    }

    func makePanel() -> ApprovalPanel {
        let panel = ApprovalPanel(
            contentRect: NSRect(x: 0, y: 0, width: ApprovalPanelView.width, height: 320),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        // The card draws its own rounded background; the window is only its shadow.
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.animationBehavior = .none
        panel.delegate = self
        return panel
    }
}
