// Draws the background of the Swiftty installer disk image.
//
// The window is 640×420 points. Finder puts Swiftty.app at (170, 215) and the
// Applications link at (470, 215) (icon centres, from the top left); this picture
// fills in around them: the `mv` line you would type to install it, a dashed arrow
// from the app to Applications, and a short hint at the bottom.
//
// Usage: swift scripts/make-dmg-background.swift <out-dir>
//        → <out-dir>/background.png and background@2x.png

import AppKit

let W: CGFloat = 640, H: CGFloat = 420
let appCenter = CGPoint(x: 170, y: 215)
let appsCenter = CGPoint(x: 470, y: 215)

let orange = NSColor(srgbRed: 0.941, green: 0.353, blue: 0.2, alpha: 1)
let ink = NSColor(srgbRed: 0.114, green: 0.102, blue: 0.094, alpha: 1)
let soft = NSColor(srgbRed: 0.55, green: 0.51, blue: 0.48, alpha: 1)

func draw(scale: CGFloat, to url: URL) {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: Int(W * scale), pixelsHigh: Int(H * scale),
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: W, height: H)
    NSGraphicsContext.saveGraphicsState()
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = ctx
    let cg = ctx.cgContext
    // Work top-down like Finder does.
    cg.translateBy(x: 0, y: H)
    cg.scaleBy(x: 1, y: -1)

    // Paper, with a warm glow behind the icons.
    NSColor(srgbRed: 0.98, green: 0.973, blue: 0.961, alpha: 1).setFill()
    cg.fill(CGRect(x: 0, y: 0, width: W, height: H))
    let glow = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                          colors: [orange.withAlphaComponent(0.13).cgColor,
                                   orange.withAlphaComponent(0).cgColor] as CFArray,
                          locations: [0, 1])!
    cg.drawRadialGradient(glow, startCenter: CGPoint(x: W / 2, y: 235), startRadius: 0,
                          endCenter: CGPoint(x: W / 2, y: 235), endRadius: 300, options: [])

    // Soft wells the two icons sit in.
    for c in [appCenter, appsCenter] {
        // Tall enough to hold the name Finder draws under the icon.
        let well = NSBezierPath(roundedRect: CGRect(x: c.x - 86, y: c.y - 84, width: 172, height: 190),
                                xRadius: 36, yRadius: 36)
        NSColor.white.withAlphaComponent(0.6).setFill()
        well.fill()
        ink.withAlphaComponent(0.06).setStroke()
        well.lineWidth = 1
        well.stroke()
    }

    // The terminal line: `$ mv Swiftty.app /Applications`.
    let mono = NSFont.monospacedSystemFont(ofSize: 15, weight: .medium)
    let parts: [(String, NSColor)] = [
        ("$ ", orange),
        ("mv ", NSColor(srgbRed: 0.56, green: 0.84, blue: 1, alpha: 1)),
        ("Swiftty.app ", NSColor(srgbRed: 0.93, green: 0.9, blue: 0.87, alpha: 1)),
        ("/Applications", NSColor(srgbRed: 0.61, green: 0.89, blue: 0.65, alpha: 1)),
    ]
    let line = NSMutableAttributedString()
    for (text, color) in parts {
        line.append(NSAttributedString(string: text, attributes: [.font: mono, .foregroundColor: color]))
    }
    let textSize = line.size()
    let caretW: CGFloat = 9
    let chipW = textSize.width + 28 + caretW + 4, chipH: CGFloat = 40
    let chip = CGRect(x: (W - chipW) / 2, y: 44, width: chipW, height: chipH)
    cg.saveGState()
    cg.setShadow(offset: CGSize(width: 0, height: 8), blur: 22,
                 color: NSColor(srgbRed: 0.35, green: 0.18, blue: 0.08, alpha: 0.28).cgColor)
    NSColor(srgbRed: 0.141, green: 0.129, blue: 0.122, alpha: 1).setFill()
    NSBezierPath(roundedRect: chip, xRadius: 12, yRadius: 12).fill()
    cg.restoreGState()
    // NSAttributedString draws flipped-aware only in a flipped NSGraphicsContext.
    let flipped = NSGraphicsContext(cgContext: cg, flipped: true)
    NSGraphicsContext.current = flipped
    let textOrigin = CGPoint(x: chip.minX + 14, y: chip.midY - textSize.height / 2)
    line.draw(at: textOrigin)
    orange.setFill()
    CGRect(x: textOrigin.x + textSize.width + 3, y: chip.midY - 9, width: caretW, height: 18).fill()

    // Dashed arrow from the app to Applications, arcing over the gap.
    let start = CGPoint(x: appCenter.x + 92, y: appCenter.y - 6)
    let end = CGPoint(x: appsCenter.x - 96, y: appsCenter.y - 6)
    let control = CGPoint(x: W / 2, y: appCenter.y - 62)
    let arrow = NSBezierPath()
    arrow.move(to: start)
    arrow.curve(to: end, controlPoint1: control, controlPoint2: control)
    arrow.lineWidth = 3
    arrow.lineCapStyle = .round
    arrow.setLineDash([0.5, 9], count: 2, phase: 0)
    orange.setStroke()
    arrow.stroke()
    // Head, aligned with the curve's direction at the end.
    let angle = atan2(end.y - control.y, end.x - control.x)
    let head = NSBezierPath()
    let len: CGFloat = 13
    head.move(to: CGPoint(x: end.x - len * cos(angle - 0.5), y: end.y - len * sin(angle - 0.5)))
    head.line(to: end)
    head.line(to: CGPoint(x: end.x - len * cos(angle + 0.5), y: end.y - len * sin(angle + 0.5)))
    head.lineWidth = 3
    head.lineCapStyle = .round
    head.lineJoinStyle = .round
    head.stroke()

    // Hint along the bottom.
    let para = NSMutableParagraphStyle()
    para.alignment = .center
    let hint = NSMutableAttributedString(
        string: "Drag Swiftty to Applications",
        attributes: [.font: NSFont.systemFont(ofSize: 15, weight: .semibold), .foregroundColor: ink,
                     .paragraphStyle: para])
    hint.draw(in: CGRect(x: 0, y: 332, width: W, height: 22))
    NSAttributedString(
        string: "or, in spirit, run the line above",
        attributes: [.font: NSFont.systemFont(ofSize: 12.5), .foregroundColor: soft, .paragraphStyle: para]
    ).draw(in: CGRect(x: 0, y: 355, width: W, height: 20))

    NSGraphicsContext.restoreGraphicsState()
    try! rep.representation(using: .png, properties: [:])!.write(to: url)
}

let outDir = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ".")
try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
draw(scale: 1, to: outDir.appendingPathComponent("background.png"))
draw(scale: 2, to: outDir.appendingPathComponent("background@2x.png"))
print("wrote \(outDir.path)/background.png and background@2x.png")
