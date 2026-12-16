import AppKit
import Testing

@testable import SuiteUI

@MainActor
@Test("a raised focus request focuses the view; the value it first sees doesn't")
func focusRequests() async {
    let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: false
    )
    let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
    window.contentView?.addSubview(view)
    window.makeFirstResponder(nil)
    let handler = FocusRequestHandler()
    handler.update(3, focus: view)
    #expect(window.firstResponder !== view)  // a value it appears with isn't a request
    handler.update(3, focus: view)
    #expect(window.firstResponder !== view)
    handler.update(4, focus: view)
    #expect(window.firstResponder === view)

    // Not in a window yet: focused on the next turn, once it is.
    let detached = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
    let other = FocusRequestHandler()
    other.update(0, focus: detached)
    other.update(1, focus: detached)
    window.contentView?.addSubview(detached)
    // The handler's block was queued first; this one runs after it.
    await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    #expect(window.firstResponder === detached)
}
