import AppKit

/// The arrow of Swiftty's icon on its own: the prompt chevron whose arms sweep back like a
/// swift's wings. It is the same outline `scripts/make-icon.swift` draws in glass on the
/// orange tile (change one, change the other).
enum AppMark {
    /// The chevron's outline in the icon's 1024-point square, drawn top-down.
    static func chevron() -> CGPath {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 250, y: 250))   // upper wing tip
        path.addCurve(to: CGPoint(x: 776, y: 512), control1: CGPoint(x: 480, y: 285), control2: CGPoint(x: 680, y: 390))
        path.addCurve(to: CGPoint(x: 250, y: 774), control1: CGPoint(x: 680, y: 634), control2: CGPoint(x: 480, y: 739))
        path.addCurve(to: CGPoint(x: 600, y: 512), control1: CGPoint(x: 400, y: 690), control2: CGPoint(x: 540, y: 600))
        path.addCurve(to: CGPoint(x: 250, y: 250), control1: CGPoint(x: 540, y: 424), control2: CGPoint(x: 400, y: 334))
        path.closeSubpath()
        return path
    }

    /// The chevron as a template image for the menu bar: macOS colors it to suit the menu
    /// bar (white on a dark one) and the item's state. Drawn when shown, so it is sharp at
    /// any scale.
    static func menuBarImage(height: CGFloat = 16) -> NSImage {
        let bounds = chevron().boundingBoxOfPath
        let scale = height / bounds.height
        let image = NSImage(size: NSSize(width: (bounds.width * scale).rounded(.up), height: height), flipped: true) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.scaleBy(x: scale, y: scale)
            context.translateBy(x: -bounds.minX, y: -bounds.minY)
            context.addPath(chevron())
            context.setFillColor(NSColor.black.cgColor)
            context.fillPath()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Swiftty"
        return image
    }
}
