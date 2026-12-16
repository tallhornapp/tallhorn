import AppKit

/// Turns a representable's `focusRequest` counter into keyboard focus: a rise makes the view first responder (now, or
/// once it's in a window), while the value a view appears with isn't a request.
@MainActor
final class FocusRequestHandler {
    private var handled: Int?

    /// Acts on `request` for `view`: the first value seen is only remembered.
    func update(_ request: Int, focus view: NSView) {
        defer { handled = request }
        guard let handled, request != handled else { return }
        if let window = view.window {
            window.makeFirstResponder(view)
        } else {
            DispatchQueue.main.async { [weak view] in view?.window?.makeFirstResponder(view) }
        }
    }
}
