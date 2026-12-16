import AppKit

/// The menu bar icon: a cloud with an upward arrow, plus a colored mark when something needs attention.
/// Healthy is a plain template image, so macOS tints it exactly like other menu bar icons.
/// Each non-healthy state has its own shape so the mark also works without color.
@MainActor
enum MenuBarIcon {
    static let mask: NSImage? = Bundle.main.url(forResource: "MenuBarCloud", withExtension: "pdf")
        .flatMap(NSImage.init(contentsOf:))

    private static var cache: [BackupModel.Health: NSImage] = [:]

    static func image(for health: BackupModel.Health) -> NSImage {
        if let cached = cache[health] { return cached }
        let image = render(dot: dotColor(health), shape: shape(health))
        cache[health] = image
        return image
    }

    private enum Shape { case dot, triangle, clock, cross, ring }

    private static func shape(_ health: BackupModel.Health) -> Shape {
        switch health {
        case .warning: .triangle
        case .late: .clock
        case .failing: .cross
        case .unknown: .ring
        case .running, .healthy: .dot
        }
    }

    private static func dotColor(_ health: BackupModel.Health) -> NSColor? {
        switch health {
        case .healthy: nil
        case .running: .systemBlue
        case .warning: .systemOrange
        case .late: .systemYellow
        case .failing: .systemRed
        case .unknown: .systemGray
        }
    }

    private static func render(dot: NSColor?, shape: Shape) -> NSImage {
        // The glyph is an 18 x 18 pt vector with its own padding, like other menu bar icons. When a
        // mark is shown, the icon grows to the right by the mark's overhang.
        let height: CGFloat = 18
        let aspect = mask.map { $0.size.width / $0.size.height } ?? 1
        let glyphWidth = (height * aspect).rounded(.up)
        let ring: CGFloat = 1.25
        // Half the mark's width: a plain dot is 3.25 pt, the clock dot is a little larger to hold its hands.
        let radius: CGFloat = shape == .dot ? 3.25 : 3.75
        let size = NSSize(width: glyphWidth + (dot == nil ? 0 : radius), height: height)
        let image = NSImage(size: size, flipped: false) { _ in
            let glyph = NSRect(x: 0, y: 0, width: glyphWidth, height: height)
            if let mask {
                mask.draw(in: glyph)
            } else {
                NSImage(systemSymbolName: "icloud.and.arrow.up.fill", accessibilityDescription: nil)?.draw(in: glyph)
            }
            if dot != nil {
                // Recolor the glyph for the current menu bar appearance; the image is not a template.
                NSColor.textColor.set()   // solid, like template icons (labelColor is slightly transparent)
                glyph.fill(using: .sourceAtop)
            }
            if let dot {
                let center = NSPoint(x: size.width - radius, y: radius + 0.5)
                let outline = markPath(shape, center: center, radius: radius)
                // Knock a clear ring out of the glyph so the mark stays legible.
                NSGraphicsContext.current?.compositingOperation = .clear
                let ringPath = outline.copy() as! NSBezierPath
                ringPath.lineWidth = ring * 2
                ringPath.lineJoinStyle = .round
                ringPath.stroke()
                ringPath.fill()
                NSGraphicsContext.current?.compositingOperation = .sourceOver
                dot.setFill()
                dot.setStroke()
                if shape == .cross {
                    let cross = NSBezierPath()
                    for direction: CGFloat in [-1, 1] {
                        cross.move(to: NSPoint(x: center.x - 2.3, y: center.y - direction * 2.3))
                        cross.line(to: NSPoint(x: center.x + 2.3, y: center.y + direction * 2.3))
                    }
                    cross.lineWidth = 2.1
                    cross.lineCapStyle = .round
                    cross.stroke()
                } else if shape == .ring {
                    let hollow = NSBezierPath(ovalIn: outline.bounds.insetBy(dx: 0.8, dy: 0.8))
                    hollow.lineWidth = 1.6
                    hollow.stroke()
                } else {
                    outline.fill()
                }
                if shape == .triangle { outline.stroke() }   // rounds the corners
                if shape == .clock {
                    // Clock hands: minute hand up, hour hand right.
                    let hands = NSBezierPath()
                    hands.move(to: NSPoint(x: center.x, y: center.y + 2.3))
                    hands.line(to: center)
                    hands.line(to: NSPoint(x: center.x + 1.7, y: center.y))
                    hands.lineWidth = 1
                    hands.lineCapStyle = .round
                    hands.lineJoinStyle = .round
                    NSColor(white: 0.1, alpha: 1).setStroke()
                    hands.stroke()
                }
            }
            return true
        }
        image.isTemplate = (dot == nil)
        return image
    }

    /// The knockout around the mark follows a circle or the warning triangle.
    private static func markPath(_ shape: Shape, center: NSPoint, radius: CGFloat) -> NSBezierPath {
        switch shape {
        case .dot, .clock, .cross, .ring:
            return NSBezierPath(ovalIn: NSRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
        case .triangle:
            // Inset by half the corner-rounding stroke so the tip and corners stay inside the icon.
            let r = radius - 0.5
            let path = NSBezierPath()
            path.move(to: NSPoint(x: center.x, y: center.y + r))
            path.line(to: NSPoint(x: center.x + r * 0.866, y: center.y - r * 0.5))
            path.line(to: NSPoint(x: center.x - r * 0.866, y: center.y - r * 0.5))
            path.close()
            path.lineWidth = 1
            path.lineJoinStyle = .round
            return path
        }
    }
}
