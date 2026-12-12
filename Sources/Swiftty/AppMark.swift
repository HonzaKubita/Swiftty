import AppKit

/// The arrow of Swiftty's icon on its own: the prompt chevron whose arms sweep back like a
/// swift's wings. It is the same outline `scripts/make-icon.swift` draws in glass on the
/// orange tile (change one, change the other).
enum AppMark {
    /// One cubic Bézier segment of the outline.
    struct Curve: Sendable {
        var to: CGPoint
        var control1: CGPoint
        var control2: CGPoint
    }

    /// Where the outline starts: the upper wing tip, in the icon's 1024-point square, top-down.
    static let start = CGPoint(x: 250, y: 250)

    /// The outline, segment by segment from `start`: out to the point, back to the lower wing
    /// tip, and along the inner edges home.
    static let curves: [Curve] = [
        Curve(to: CGPoint(x: 776, y: 512), control1: CGPoint(x: 480, y: 285), control2: CGPoint(x: 680, y: 390)),
        Curve(to: CGPoint(x: 250, y: 774), control1: CGPoint(x: 680, y: 634), control2: CGPoint(x: 480, y: 739)),
        Curve(to: CGPoint(x: 600, y: 512), control1: CGPoint(x: 400, y: 690), control2: CGPoint(x: 540, y: 600)),
        Curve(to: CGPoint(x: 250, y: 250), control1: CGPoint(x: 540, y: 424), control2: CGPoint(x: 400, y: 334)),
    ]

    /// The chevron's outline in the icon's 1024-point square, drawn top-down.
    static func chevron() -> CGPath {
        let path = CGMutablePath()
        path.move(to: start)
        for curve in curves {
            path.addCurve(to: curve.to, control1: curve.control1, control2: curve.control2)
        }
        path.closeSubpath()
        return path
    }

    /// The icon's tile in its 1024-point square: the rounded square macOS app icons share.
    static let tileRect = CGRect(x: 100, y: 100, width: 824, height: 824)

    /// A rounded rectangle with continuous corners, like an app icon's.
    static func squircle(_ r: CGRect, radius: CGFloat) -> CGPath {
        let p = CGMutablePath()
        let rr = min(radius * 1.12, min(r.width, r.height) / 2)
        p.move(to: CGPoint(x: r.minX + rr, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX - rr, y: r.minY))
        p.addCurve(to: CGPoint(x: r.maxX, y: r.minY + rr), control1: CGPoint(x: r.maxX - rr * 0.25, y: r.minY), control2: CGPoint(x: r.maxX, y: r.minY + rr * 0.25))
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY - rr))
        p.addCurve(to: CGPoint(x: r.maxX - rr, y: r.maxY), control1: CGPoint(x: r.maxX, y: r.maxY - rr * 0.25), control2: CGPoint(x: r.maxX - rr * 0.25, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX + rr, y: r.maxY))
        p.addCurve(to: CGPoint(x: r.minX, y: r.maxY - rr), control1: CGPoint(x: r.minX + rr * 0.25, y: r.maxY), control2: CGPoint(x: r.minX, y: r.maxY - rr * 0.25))
        p.addLine(to: CGPoint(x: r.minX, y: r.minY + rr))
        p.addCurve(to: CGPoint(x: r.minX + rr, y: r.minY), control1: CGPoint(x: r.minX, y: r.minY + rr * 0.25), control2: CGPoint(x: r.minX + rr * 0.25, y: r.minY))
        p.closeSubpath()
        return p
    }

    /// The icon's tile as a path.
    static func tile() -> CGPath { squircle(tileRect, radius: 185) }
}
