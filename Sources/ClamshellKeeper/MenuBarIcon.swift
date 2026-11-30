import AppKit

/// Menu bar status icons, drawn as vector template images.
///
/// Follows Apple's menu bar extra conventions: a monochrome template image
/// (alpha is the mask, colour is ignored) on an 18x18pt canvas inside the
/// fixed 22pt menu bar working area. Because they are drawn on demand they
/// stay sharp at every backing scale and adapt to light/dark menu bars and
/// the highlighted state automatically.
///
/// Both states share a closed laptop seen edge-on (a rounded slab):
/// - on:  solid slab with a rising sun above it (staying awake)
/// - off: outlined slab with a crescent moon above it (will sleep)
enum MenuBarIcon {
    static let canvas = NSSize(width: 18, height: 18)
    private static let stroke: CGFloat = 1.5

    // Closed laptop slab, shared by both states (y grows upwards).
    private static let slab = NSRect(x: 2, y: 3, width: 14, height: 5)

    static let on: NSImage = make(description: "Clamshell keep-awake on") {
        NSBezierPath(roundedRect: slab, xRadius: slab.height / 2, yRadius: slab.height / 2).fill()

        // Half sun resting on the slab, with three rays.
        let center = NSPoint(x: slab.midX, y: slab.maxY + 1)
        let sun = NSBezierPath()
        sun.appendArc(withCenter: center, radius: 2.5, startAngle: 0, endAngle: 180)
        sun.close()
        sun.fill()

        let rays = NSBezierPath()
        rays.lineWidth = stroke
        rays.lineCapStyle = .round
        for degrees in [45.0, 90.0, 135.0] {
            let angle = degrees * .pi / 180
            rays.move(to: point(center, angle, 4.25))
            rays.line(to: point(center, angle, 6.75))
        }
        rays.stroke()
    }

    static let off: NSImage = make(description: "Clamshell keep-awake off") {
        let inset = slab.insetBy(dx: stroke / 2, dy: stroke / 2)
        let outline = NSBezierPath(roundedRect: inset, xRadius: inset.height / 2, yRadius: inset.height / 2)
        outline.lineWidth = stroke
        outline.stroke()

        // Crescent moon: a disc with an offset disc erased from it.
        let moonCenter = NSPoint(x: slab.midX, y: 13)
        let radius: CGFloat = 3.5
        NSBezierPath(ovalIn: rect(around: moonCenter, radius: radius)).fill()
        NSGraphicsContext.current?.saveGraphicsState()
        NSGraphicsContext.current?.compositingOperation = .clear
        NSBezierPath(ovalIn: rect(
            around: NSPoint(x: moonCenter.x + 2.25, y: moonCenter.y + 1.5),
            radius: radius - 0.25
        )).fill()
        NSGraphicsContext.current?.restoreGraphicsState()
    }

    private static func make(description: String, draw: @escaping () -> Void) -> NSImage {
        let image = NSImage(size: canvas, flipped: false) { _ in
            NSColor.black.set()
            draw()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = description
        return image
    }

    private static func point(_ center: NSPoint, _ angle: Double, _ radius: CGFloat) -> NSPoint {
        NSPoint(x: center.x + radius * CGFloat(cos(angle)), y: center.y + radius * CGFloat(sin(angle)))
    }

    private static func rect(around center: NSPoint, radius: CGFloat) -> NSRect {
        NSRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
    }
}
