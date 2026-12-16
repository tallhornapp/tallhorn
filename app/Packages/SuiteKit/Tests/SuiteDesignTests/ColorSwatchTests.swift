import AppKit
import SuiteDesign
import Testing

/// Draws `image` into a bitmap under `appearance` and returns the pixel at `point` (bottom-left origin).
@MainActor
private func pixel(of image: NSImage, at point: NSPoint, appearance: NSAppearance.Name) throws -> NSColor {
    let rep = try #require(
        NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(image.size.width), pixelsHigh: Int(image.size.height),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
    let appearance = try #require(NSAppearance(named: appearance))
    appearance.performAsCurrentDrawingAppearance {
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(origin: .zero, size: image.size))
        NSGraphicsContext.restoreGraphicsState()
    }
    return try #require(rep.colorAt(x: Int(point.x), y: Int(image.size.height - 1 - point.y)))
}

@MainActor
@Test("a color swatch is not a template image, so menus draw it in its own color")
func swatchIsNotATemplate() {
    let image = ColorSwatch.nsImage(.systemOrange)
    #expect(!image.isTemplate)
    #expect(image.size == NSSize(width: 14, height: 14))
}

@MainActor
@Test("a color swatch fills its circle with the color and leaves the corners clear, in light and dark")
func swatchDrawsTheColor() throws {
    let image = ColorSwatch.nsImage(.systemOrange)
    for name in [NSAppearance.Name.aqua, .darkAqua] {
        let centre = try pixel(of: image, at: NSPoint(x: 7, y: 7), appearance: name)
        var expected = NSColor.systemOrange
        NSAppearance(named: name)?.performAsCurrentDrawingAppearance {
            expected = NSColor.systemOrange.usingColorSpace(.deviceRGB) ?? .systemOrange
        }
        let drawn = try #require(centre.usingColorSpace(.deviceRGB))
        #expect(abs(drawn.redComponent - expected.redComponent) < 0.05, "\(name.rawValue)")
        #expect(abs(drawn.greenComponent - expected.greenComponent) < 0.05, "\(name.rawValue)")
        #expect(abs(drawn.blueComponent - expected.blueComponent) < 0.05, "\(name.rawValue)")
        #expect(try pixel(of: image, at: NSPoint(x: 0, y: 0), appearance: name).alphaComponent == 0)
    }
}

@MainActor
@Test("the SwiftUI swatch can be built at another size")
func swatchSizes() {
    #expect(ColorSwatch.nsImage(.systemBlue, side: 20, diameter: 16).size == NSSize(width: 20, height: 20))
    _ = ColorSwatch.image(.systemBlue)
}
