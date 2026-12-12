import AppKit

/// One of the looks Settings › Icons offers.
protocol IconStyle: CaseIterable, Identifiable, Hashable where AllCases: RandomAccessCollection {
    var title: String { get }
}

/// What the Dock shows for Swiftty while it runs (Settings › Icons).
///
/// The classic icon is the app bundle's own, made by `scripts/make-icon.swift`. The others are
/// drawn here from the same chevron and tile (`AppMark`) and handed to the Dock through
/// `NSApp.applicationIconImage`. That is the Dock tile of the running app: Finder, and the
/// Dock while Swiftty isn't running, show the bundle's icon.
enum DockIconStyle: String, IconStyle, Sendable {
    case classic, dark, light, blueprint, phosphor

    var id: Self { self }

    var title: String {
        switch self {
        case .classic: "Classic"
        case .dark: "Dark"
        case .light: "Light"
        case .blueprint: "Blueprint"
        case .phosphor: "Phosphor"
        }
    }

    /// The image to give the Dock: nil for the classic icon, which is the bundle's.
    @MainActor var dockImage: NSImage? {
        self == .classic ? nil : preview
    }

    /// The icon as it looks, for Settings to show.
    @MainActor var preview: NSImage {
        if let image = Self.drawn[self] { return image }
        let image = render()
        Self.drawn[self] = image
        return image
    }

    @MainActor private static var drawn: [DockIconStyle: NSImage] = [:]

    private func render() -> NSImage {
        switch self {
        case .classic:
            // The bundle's icon. (Run straight from the build folder there is none: the generic one.)
            return Bundle.main.image(forResource: "AppIcon") ?? NSWorkspace.shared.icon(for: .application)
        case .dark: return IconCanvas.draw(Self.drawDark)
        case .light: return IconCanvas.draw(Self.drawLight)
        case .blueprint: return IconCanvas.draw(Self.drawBlueprint)
        case .phosphor: return IconCanvas.draw(Self.drawPhosphor)
        }
    }

    // MARK: Black and white

    /// A black tile with a white chevron.
    private static func drawDark(_ c: IconCanvas) {
        c.tileBackground(shadow: 0.40) { c in
            c.linear([(0, 0x3A3A3E), (0.55, 0x1C1C1F), (1, 0x08080A)])
            c.radial(at: CGPoint(x: 300, y: 220), radius: 640, [(0, 0xFFFFFF, 0.10), (1, 0xFFFFFF, 0)])
        }
        c.rim([(0, 0xFFFFFF, 0.38), (0.45, 0xFFFFFF, 0.06), (1, 0xFFFFFF, 0.14)])
        c.chevron(shadow: (0x000000, 0.6)) { c in
            c.linear([(0, 0xFFFFFF), (1, 0xD9D9DE)], from: 250, to: 780)
        }
    }

    /// A white tile with a black chevron.
    private static func drawLight(_ c: IconCanvas) {
        c.tileBackground(shadow: 0.22) { c in
            c.linear([(0, 0xFFFFFF), (0.6, 0xF4F4F6), (1, 0xE2E2E6)])
        }
        c.rim([(0, 0xFFFFFF, 0.9), (0.5, 0x000000, 0.05), (1, 0x000000, 0.12)])
        c.chevron(shadow: (0x000000, 0.22)) { c in
            c.linear([(0, 0x2C2C30), (1, 0x000000)], from: 250, to: 780)
        }
    }

    // MARK: Blueprint

    /// The chevron as a drawing on blueprint paper, like Apple's developer tools: a grid, the
    /// construction lines and the curve's Bézier handles.
    private static func drawBlueprint(_ c: IconCanvas) {
        let ink = 0xFFFFFF as UInt32
        c.tileBackground(shadow: 0.34) { c in
            c.linear([(0, 0x3C7FD9), (0.5, 0x2560B8), (1, 0x163F8A)])
            c.radial(at: CGPoint(x: 300, y: 240), radius: 700, [(0, 0xFFFFFF, 0.14), (1, 0xFFFFFF, 0)])
        }
        c.clipped(to: AppMark.tile()) { c in
            // The paper's grid: fine lines, and every fourth one stronger.
            let r = AppMark.tileRect
            for i in stride(from: r.minX, through: r.maxX, by: 32) {
                let major = Int(i - r.minX) % 128 == 0
                c.ctx.setStrokeColor(c.color(ink, major ? 0.20 : 0.08))
                c.ctx.setLineWidth(major ? 3 : 2)
                c.ctx.strokeLineSegments(between: [CGPoint(x: i, y: r.minY), CGPoint(x: i, y: r.maxY),
                                                   CGPoint(x: r.minX, y: i), CGPoint(x: r.maxX, y: i)])
            }
            // Construction: centre lines, a circle through the point, and the angle of the wings.
            c.ctx.setStrokeColor(c.color(ink, 0.42))
            c.ctx.setLineWidth(3)
            c.ctx.setLineDash(phase: 0, lengths: [18, 12])
            c.ctx.strokeLineSegments(between: [CGPoint(x: 512, y: r.minY), CGPoint(x: 512, y: r.maxY),
                                               CGPoint(x: r.minX, y: 512), CGPoint(x: r.maxX, y: 512)])
            c.ctx.strokeEllipse(in: CGRect(x: 512 - 264, y: 512 - 264, width: 528, height: 528))
            c.ctx.strokeLineSegments(between: [CGPoint(x: 160, y: 162), CGPoint(x: 862, y: 512),
                                               CGPoint(x: 160, y: 862), CGPoint(x: 862, y: 512)])
            c.ctx.setLineDash(phase: 0, lengths: [])
        }
        // The chevron, inked in outline over a faint wash.
        c.ctx.addPath(AppMark.chevron())
        c.ctx.setFillColor(c.color(ink, 0.16))
        c.ctx.fillPath()
        c.ctx.addPath(AppMark.chevron())
        c.ctx.setStrokeColor(c.color(ink, 1))
        c.ctx.setLineWidth(11)
        c.ctx.setLineJoin(.round)
        c.ctx.strokePath()
        // The Bézier handles of the outer edge, as an editor shows them.
        var from = AppMark.start
        for curve in AppMark.curves {
            c.ctx.setStrokeColor(c.color(ink, 0.7))
            c.ctx.setLineWidth(3.5)
            c.ctx.strokeLineSegments(between: [from, curve.control1, curve.to, curve.control2])
            for handle in [curve.control1, curve.control2] {
                c.ctx.setFillColor(c.color(0x245CB0))
                c.ctx.fillEllipse(in: CGRect(x: handle.x - 11, y: handle.y - 11, width: 22, height: 22))
                c.ctx.setLineWidth(5)
                c.ctx.setStrokeColor(c.color(ink, 1))
                c.ctx.strokeEllipse(in: CGRect(x: handle.x - 11, y: handle.y - 11, width: 22, height: 22))
            }
            from = curve.to
        }
        for anchor in [AppMark.start] + AppMark.curves.map(\.to) {
            c.ctx.setFillColor(c.color(ink, 1))
            c.ctx.fill(CGRect(x: anchor.x - 15, y: anchor.y - 15, width: 30, height: 30))
        }
        c.rim([(0, 0xFFFFFF, 0.45), (0.45, 0xFFFFFF, 0.08), (1, 0xFFFFFF, 0.2)])
    }

    // MARK: Phosphor

    /// A green chevron glowing on an old terminal's black glass.
    private static func drawPhosphor(_ c: IconCanvas) {
        c.tileBackground(shadow: 0.40) { c in
            c.linear([(0, 0x10241A), (0.6, 0x07120C), (1, 0x020604)])
            c.radial(at: CGPoint(x: 512, y: 512), radius: 520, [(0, 0x2BFF88, 0.16), (1, 0x2BFF88, 0)])
            // Scan lines.
            c.ctx.setFillColor(c.color(0x000000, 0.28))
            for y in stride(from: AppMark.tileRect.minY, to: AppMark.tileRect.maxY, by: 12) {
                c.ctx.fill(CGRect(x: AppMark.tileRect.minX, y: y, width: AppMark.tileRect.width, height: 5))
            }
        }
        c.rim([(0, 0x9CFFC8, 0.35), (0.45, 0xFFFFFF, 0.05), (1, 0x9CFFC8, 0.14)])
        // The glow, then the chevron on it.
        for blur in [90.0, 36.0] {
            c.ctx.saveGState()
            c.ctx.setShadow(offset: .zero, blur: blur, color: c.color(0x2BFF88, 0.9))
            c.ctx.addPath(AppMark.chevron())
            c.ctx.setFillColor(c.color(0x2BFF88))
            c.ctx.fillPath()
            c.ctx.restoreGState()
        }
        c.clipped(to: AppMark.chevron()) { c in
            c.linear([(0, 0xD8FFE8), (0.45, 0x6BFFAE), (1, 0x2BE07A)], from: 250, to: 780)
        }
    }
}

/// What macOS shows for Swiftty in the menu bar (Settings › Icons). Every style is a template
/// image: macOS colors it to suit the menu bar (white on a dark one) and the item's state.
enum MenuBarIconStyle: String, IconStyle, Sendable {
    case chevron, outline, prompt, badge, window

    var id: Self { self }

    var title: String {
        switch self {
        case .chevron: "Chevron"
        case .outline: "Outline"
        case .prompt: "Prompt"
        case .badge: "Badge"
        case .window: "Window"
        }
    }

    /// The part of the icon's 1024-point square the style draws in.
    private var bounds: CGRect {
        switch self {
        case .chevron: AppMark.chevron().boundingBoxOfPath
        case .outline: AppMark.chevron().boundingBoxOfPath.insetBy(dx: -Self.outlineWidth / 2, dy: -Self.outlineWidth / 2)
        case .prompt: AppMark.chevron().boundingBoxOfPath.union(Self.cursor)
        case .badge, .window: AppMark.tileRect
        }
    }

    /// The line the outline style is drawn with, in the 1024-point square.
    private static let outlineWidth: CGFloat = 56
    /// The prompt style's cursor, after the chevron.
    private static let cursor = CGRect(x: 690, y: 684, width: 320, height: 90)

    /// The icon, drawn when shown so it is sharp at any scale.
    func image(height: CGFloat = 16) -> NSImage {
        let bounds = bounds
        let scale = height / bounds.height
        let image = NSImage(size: NSSize(width: (bounds.width * scale).rounded(.up), height: height), flipped: true) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.scaleBy(x: scale, y: scale)
            context.translateBy(x: -bounds.minX, y: -bounds.minY)
            context.setFillColor(NSColor.black.cgColor)
            context.setStrokeColor(NSColor.black.cgColor)
            self.draw(in: context)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Swiftty"
        return image
    }

    private func draw(in context: CGContext) {
        switch self {
        case .chevron:
            context.addPath(AppMark.chevron())
            context.fillPath()
        case .outline:
            context.addPath(AppMark.chevron())
            context.setLineWidth(Self.outlineWidth)
            context.setLineJoin(.round)
            context.strokePath()
        case .prompt:
            context.addPath(AppMark.chevron())
            context.addPath(CGPath(roundedRect: Self.cursor, cornerWidth: 22, cornerHeight: 22, transform: nil))
            context.fillPath()
        case .badge:
            // The tile, with the chevron cut out of it.
            context.addPath(AppMark.tile())
            context.addPath(Self.inTile(AppMark.chevron(), scale: 0.78))
            context.fillPath(using: .evenOdd)
        case .window:
            // A window's outline with a prompt in it.
            let frame = AppMark.squircle(AppMark.tileRect.insetBy(dx: 36, dy: 36), radius: 150)
            context.addPath(frame)
            context.setLineWidth(72)
            context.strokePath()
            let prompt = CGMutablePath()
            prompt.addPath(AppMark.chevron())
            prompt.addPath(CGPath(roundedRect: Self.cursor, cornerWidth: 22, cornerHeight: 22, transform: nil))
            context.addPath(Self.inTile(prompt, scale: 0.6))
            context.fillPath()
        }
    }

    /// A shape of the 1024-point square, scaled about the tile's centre.
    private static func inTile(_ path: CGPath, scale: CGFloat) -> CGPath {
        let box = path.boundingBoxOfPath
        var transform = CGAffineTransform(translationX: 512, y: 512)
            .scaledBy(x: scale, y: scale)
            .translatedBy(x: -box.midX, y: -box.midY)
        return path.copy(using: &transform) ?? path
    }
}

/// A 1024-pixel square to draw an app icon in, top-down like `scripts/make-icon.swift`.
struct IconCanvas {
    static let size: CGFloat = 1024
    let ctx: CGContext
    let space = CGColorSpace(name: CGColorSpace.displayP3)!

    static func draw(_ body: (IconCanvas) -> Void) -> NSImage {
        let space = CGColorSpace(name: CGColorSpace.displayP3)!
        let ctx = CGContext(data: nil, width: Int(size), height: Int(size), bitsPerComponent: 8, bytesPerRow: 0,
                            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.translateBy(x: 0, y: size)
        ctx.scaleBy(x: 1, y: -1)
        body(IconCanvas(ctx: ctx))
        // 1024 pixels: a 512-point icon at 2x.
        return NSImage(cgImage: ctx.makeImage()!, size: NSSize(width: size / 2, height: size / 2))
    }

    func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
        CGColor(colorSpace: space, components: [CGFloat(hex >> 16 & 0xff) / 255, CGFloat(hex >> 8 & 0xff) / 255,
                                                CGFloat(hex & 0xff) / 255, alpha])!
    }

    private func gradient(_ stops: [(CGFloat, UInt32, CGFloat)]) -> CGGradient {
        CGGradient(colorsSpace: space, colors: stops.map { color($0.1, $0.2) } as CFArray, locations: stops.map(\.0))!
    }

    private static let extend: CGGradientDrawingOptions = [.drawsBeforeStartLocation, .drawsAfterEndLocation]

    /// Fills the current clip with a gradient, top left to bottom right of the tile.
    func linear(_ stops: [(CGFloat, UInt32)]) {
        let r = AppMark.tileRect
        ctx.drawLinearGradient(gradient(stops.map { ($0.0, $0.1, 1) }), start: CGPoint(x: r.minX, y: r.minY),
                               end: CGPoint(x: r.maxX, y: r.maxY), options: Self.extend)
    }

    /// Fills the current clip with a gradient from top (`from`) to bottom (`to`).
    func linear(_ stops: [(CGFloat, UInt32)], from: CGFloat, to: CGFloat) {
        ctx.drawLinearGradient(gradient(stops.map { ($0.0, $0.1, 1) }), start: CGPoint(x: 0, y: from),
                               end: CGPoint(x: 0, y: to), options: Self.extend)
    }

    func radial(at center: CGPoint, radius: CGFloat, _ stops: [(CGFloat, UInt32, CGFloat)]) {
        ctx.drawRadialGradient(gradient(stops), startCenter: center, startRadius: 0,
                               endCenter: center, endRadius: radius, options: [])
    }

    func clipped(to path: CGPath, _ body: (IconCanvas) -> Void) {
        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()
        body(self)
        ctx.restoreGState()
    }

    /// The tile with its drop shadow, filled by `fill` (drawn clipped to it).
    func tileBackground(shadow: CGFloat, _ fill: (IconCanvas) -> Void) {
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: 16), blur: 36, color: color(0x000000, shadow))
        ctx.addPath(AppMark.tile())
        ctx.setFillColor(color(0x000000))
        ctx.fillPath()
        ctx.restoreGState()
        clipped(to: AppMark.tile(), fill)
    }

    /// Light along the tile's edge.
    func rim(_ stops: [(CGFloat, UInt32, CGFloat)]) {
        ctx.saveGState()
        ctx.addPath(AppMark.tile())
        ctx.setLineWidth(6)
        ctx.replacePathWithStrokedPath()
        ctx.clip()
        let r = AppMark.tileRect
        ctx.drawLinearGradient(gradient(stops), start: CGPoint(x: r.minX, y: r.minY),
                               end: CGPoint(x: r.maxX, y: r.maxY), options: Self.extend)
        ctx.restoreGState()
    }

    /// The chevron with the shadow it casts on the tile, filled by `fill`.
    func chevron(shadow: (UInt32, CGFloat), _ fill: (IconCanvas) -> Void) {
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: 22), blur: 44, color: color(shadow.0, shadow.1))
        ctx.addPath(AppMark.chevron())
        ctx.setFillColor(color(0x000000))
        ctx.fillPath()
        ctx.restoreGState()
        clipped(to: AppMark.chevron(), fill)
    }
}
