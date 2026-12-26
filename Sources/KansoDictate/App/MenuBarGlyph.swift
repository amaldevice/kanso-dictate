import AppKit

/// The Kanso gate as a menu bar template image: a lintel, two posts and a sun.
/// Coordinates are those of the 512-unit logo art, y pointing down.
enum MenuBarGlyph {
    static let size = NSSize(width: 21, height: 18)

    /// - Parameters:
    ///   - sunScale: sun size relative to the logo (1 = as drawn).
    ///   - sunOffset: how far the sun sits above its resting place, in art units.
    static func image(sunScale: CGFloat = 1, sunOffset: CGFloat = 0) -> NSImage {
        let image = NSImage(size: size, flipped: true) { rect in
            let scale = rect.height / 320
            let transform = NSAffineTransform()
            transform.translateX(by: rect.midX - 256 * scale, yBy: rect.midY - 264 * scale)
            transform.scale(by: scale)
            transform.concat()

            NSColor.black.setFill()
            let lintel = NSBezierPath()
            lintel.move(to: NSPoint(x: 84, y: 128))
            lintel.curve(to: NSPoint(x: 428, y: 128), controlPoint: NSPoint(x: 256, y: 156))
            lintel.line(to: NSPoint(x: 410, y: 184))
            lintel.curve(to: NSPoint(x: 102, y: 184), controlPoint: NSPoint(x: 256, y: 202))
            lintel.close()
            lintel.fill()
            NSRect(x: 142, y: 180, width: 40, height: 220).fill()
            NSRect(x: 330, y: 180, width: 40, height: 220).fill()

            let radius = 56 * sunScale
            NSBezierPath(ovalIn: NSRect(
                x: 256 - radius, y: 312 - sunOffset - radius,
                width: radius * 2, height: radius * 2
            )).fill()
            return true
        }
        image.isTemplate = true
        return image
    }
}
