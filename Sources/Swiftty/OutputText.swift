import AppKit
import SwiftUI
import TerminalKit

/// A finished command's output: a read-only native text view, so selection,
/// copy, drag, Look Up, services and the find bar all work as in any Mac app.
///
/// Its height is how the text wraps at the width it is offered, and SwiftUI asks for it in
/// `sizeThatFits`: the text view lays the text out at that width and answers, in the same
/// layout pass.
struct OutputText: NSViewRepresentable {
    let text: StyledText
    /// What a right click on the text offers after the text's own (Copy, Look Up).
    var menu: (@MainActor () -> [MenuEntry])?
    /// What a click and a right click on a link in the text do; nil opens links as they are.
    var links: LinkActions?
    @Environment(\.colorScheme) private var colorScheme

    func makeNSView(context: Context) -> OutputTextView {
        let v = OutputTextView(usingTextLayoutManager: false)
        v.isEditable = false
        v.isSelectable = true
        v.drawsBackground = false
        v.isRichText = true
        v.usesFindBar = true
        v.isIncrementalSearchingEnabled = true
        v.textContainerInset = .zero
        v.textContainer?.lineFragmentPadding = 0
        // The container's width is set when the text is measured (and follows the frame after).
        v.textContainer?.widthTracksTextView = false
        v.isVerticallyResizable = false
        v.isHorizontallyResizable = false
        v.linkTextAttributes = [.underlineStyle: NSUnderlineStyle.single.rawValue, .cursor: NSCursor.pointingHand]
        return v
    }

    func updateNSView(_ v: OutputTextView, context: Context) {
        v.menuEntries = menu
        v.links = links
        let dark = colorScheme == .dark
        if v.shown != text || v.shownDark != dark {
            v.shown = text
            v.shownDark = dark
            v.textStorage?.setAttributedString(OutputStyler.attributed(text, dark: dark))
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView v: OutputTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        return CGSize(width: width, height: v.height(forWidth: width))
    }
}

/// A text view where a click on a link whose text says it goes elsewhere than it does
/// (`needsCommand`) opens it only with ⌘.
class LinkTextView: NSTextView {
    /// "Open Link" and VoiceOver also end in `clicked`, without a click: those always open.
    var isPlainClick = false

    override func mouseDown(with event: NSEvent) {
        isPlainClick = !event.modifierFlags.contains(.command)
        defer { isPlainClick = false }
        super.mouseDown(with: event)
    }

    override func clicked(onLink link: Any, at charIndex: Int) {
        if isPlainClick, textStorage?.attribute(.needsCommand, at: charIndex, effectiveRange: nil) != nil { return }
        open(link, at: charIndex)
    }

    func open(_ link: Any, at index: Int) { super.clicked(onLink: link, at: index) }
}

final class OutputTextView: LinkTextView {
    var shown: StyledText?
    var shownDark = false
    var menuEntries: (@MainActor () -> [MenuEntry])?
    var links: LinkActions?

    /// The text's own menu (Copy and the rest, for what is selected), then what the link
    /// under the click offers, then the block's and the pane's.
    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event) ?? NSMenu()
        if let link = link(at: convert(event.locationInWindow, from: nil)), let entries = links?.menu(link) { menu.add(entries) }
        if let entries = menuEntries?() { menu.add(entries) }
        return menu
    }

    /// The link drawn at a point of the view, if one is.
    private func link(at point: NSPoint) -> URL? {
        guard let layoutManager, let textContainer, let textStorage, textStorage.length > 0 else { return nil }
        let inContainer = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
        let glyph = layoutManager.glyphIndex(for: inContainer, in: textContainer)
        // (A point past the end of a line is on no character, though one is nearest to it.)
        guard layoutManager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: textContainer).contains(inContainer) else { return nil }
        return textStorage.attribute(.link, at: layoutManager.characterIndexForGlyph(at: glyph), effectiveRange: nil) as? URL
    }

    /// The pane decides what opens (see `PaneModel.clicked`).
    override func open(_ link: Any, at index: Int) {
        guard let links, let url = link as? URL else { return super.open(link, at: index) }
        links.open(url)
    }

    // Let the enclosing scroll view scroll; don't grab focus rings.
    override var focusRingType: NSFocusRingType { get { .none } set {} }

    /// The height of the text wrapped to `width`: the text is laid out at that width, which
    /// is the width the view is about to be given.
    func height(forWidth width: CGFloat) -> CGFloat {
        guard let lm = layoutManager, let tc = textContainer, let storage = textStorage, storage.length > 0 else { return 0 }
        if tc.size.width != width { tc.size = NSSize(width: width, height: .greatestFiniteMagnitude) }
        lm.ensureLayout(for: tc)
        return ceil(lm.usedRect(for: tc).height)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if let tc = textContainer, newSize.width > 0, tc.size.width != newSize.width {
            tc.size = NSSize(width: newSize.width, height: .greatestFiniteMagnitude)
        }
    }
}

extension NSAttributedString.Key {
    /// Text the program linked itself; the value is the address, or "" for one that can't be opened.
    static let programLink = NSAttributedString.Key("SwifttyProgramLink")
    /// A link that only ⌘-click opens.
    static let needsCommand = NSAttributedString.Key("SwifttyNeedsCommand")
}

/// Turns styled terminal output into an attributed string for the current appearance.
@MainActor
enum OutputStyler {
    static let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
    static let bold = NSFont.monospacedSystemFont(ofSize: 13, weight: .bold)

    static func attributed(_ text: StyledText, dark: Bool) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byCharWrapping
        paragraph.lineSpacing = 2
        let palette = (dark ? TerminalTheme.darkPalette : TerminalTheme.lightPalette).compactMap(NSColor.init(hex:))
        for run in text.runs {
            let s = run.style
            var fg = color(s.fg, palette: palette) ?? .labelColor
            var bg = color(s.bg, palette: palette)
            if s.inverse {
                let oldFg = fg
                fg = bg ?? .textBackgroundColor
                bg = oldFg
            }
            if s.faint { fg = fg.withAlphaComponent(0.55) }
            var f = s.bold ? bold : font
            if s.italic { f = NSFontManager.shared.convert(f, toHaveTrait: .italicFontMask) }
            var attrs: [NSAttributedString.Key: Any] = [.font: f, .foregroundColor: s.invisible ? NSColor.clear : fg, .paragraphStyle: paragraph]
            if let bg { attrs[.backgroundColor] = bg }
            if s.underline { attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue }
            if s.strikethrough { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let link = s.link { attrs[.link] = link }
            if s.isLinked { attrs[.programLink] = s.link?.absoluteString ?? "" }
            out.append(NSAttributedString(string: run.text, attributes: attrs))
        }
        // Web addresses are links: underlined, and a click opens them.
        let written = LinkFinder.links(in: out.string)
        for link in written where !hasProgramLink(out, in: link.range) {
            out.addAttribute(.link, value: link.url, range: link.range)
        }
        markProgramLinks(in: out, written: written)
        return out
    }

    /// Whether the program linked any of the text there itself.
    private static func hasProgramLink(_ text: NSAttributedString, in range: NSRange) -> Bool {
        var found = false
        text.enumerateAttribute(.programLink, in: range) { value, _, stop in
            if value != nil { found = true; stop.pointee = true }
        }
        return found
    }

    /// The address behind a program's link shows when the pointer rests on it. One whose
    /// text is another address opens only with ⌘ (see `LinkTextView`).
    private static func markProgramLinks(in out: NSMutableAttributedString, written: [LinkFinder.Link]) {
        var links: [(url: URL, range: NSRange)] = []
        let text = out.string as NSString
        out.enumerateAttribute(.programLink, in: NSRange(location: 0, length: out.length)) { value, range, _ in
            guard value != nil, let url = out.attribute(.link, at: range.location, effectiveRange: nil) as? URL else { return }
            // Line by line, as the terminal judges a link while the program runs.
            var start = range.location
            while start < range.upperBound {
                let end = min(text.lineRange(for: NSRange(location: start, length: 0)).upperBound, range.upperBound)
                links.append((url, NSRange(location: start, length: end - start)))
                start = end
            }
        }
        var next = 0
        for link in links {
            // (Both are in the text's order: the addresses before this link are done with.)
            while next < written.count, written[next].range.upperBound <= link.range.location { next += 1 }
            let near = written[next...].prefix { $0.range.location < link.range.upperBound }
            let misleads = LinkFinder.misleads(link.url, at: link.range, written: Array(near))
            out.addAttribute(.toolTip, value: LinkFinder.tip(for: link.url, needsCommand: misleads), range: link.range)
            if misleads { out.addAttribute(.needsCommand, value: true, range: link.range) }
        }
    }

    static func color(_ c: TermColor, palette: [NSColor]) -> NSColor? {
        switch c {
        case .default:
            return nil
        case .rgb(let r, let g, let b):
            return NSColor(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
        case .palette(let i):
            if Int(i) < palette.count { return palette[Int(i)] }
            if i >= 232 {
                let v = CGFloat(8 + Int(i - 232) * 10) / 255
                return NSColor(srgbRed: v, green: v, blue: v, alpha: 1)
            }
            let n = Int(i) - 16
            let steps: [CGFloat] = [0, 95, 135, 175, 215, 255]
            return NSColor(srgbRed: steps[n / 36] / 255, green: steps[(n / 6) % 6] / 255, blue: steps[n % 6] / 255, alpha: 1)
        }
    }
}

extension NSColor {
    convenience init?(hex: String) {
        let s = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return nil }
        self.init(srgbRed: CGFloat(v >> 16 & 0xff) / 255, green: CGFloat(v >> 8 & 0xff) / 255, blue: CGFloat(v & 0xff) / 255, alpha: 1)
    }
}
