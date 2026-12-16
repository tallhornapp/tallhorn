import AppKit
import SwiftUI

/// A small filled circle in one color, for menus and pop-up buttons that let people pick a color.
///
/// SwiftUI hands a `Picker`'s or `Menu`'s images to AppKit as template images, which menus draw in their
/// text color, so a tinted SF Symbol shows up black. This image isn't a template, so it keeps its color, and
/// it draws itself for the current appearance, so dynamic system colors stay right in light and dark mode.
public enum ColorSwatch {
    /// The swatch as an `NSImage`: a circle `diameter` points across, centred in a square `side` points wide.
    public static func nsImage(_ color: NSColor, side: CGFloat = 14, diameter: CGFloat = 12) -> NSImage {
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            let inset = (rect.width - diameter) / 2
            let circle = NSBezierPath(ovalIn: rect.insetBy(dx: inset + 0.25, dy: inset + 0.25))
            color.setFill()
            circle.fill()
            // A hairline edge keeps light colors (yellow, gray) visible on a light menu.
            NSColor.black.withAlphaComponent(0.15).setStroke()
            circle.lineWidth = 0.5
            circle.stroke()
            return true
        }
        image.isTemplate = false
        return image
    }

    /// The swatch for SwiftUI labels, drawn in its own colors rather than tinted.
    public static func image(_ color: NSColor, side: CGFloat = 14, diameter: CGFloat = 12) -> Image {
        Image(nsImage: nsImage(color, side: side, diameter: diameter)).renderingMode(.original)
    }
}
