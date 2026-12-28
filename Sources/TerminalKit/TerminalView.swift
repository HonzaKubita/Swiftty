import AppKit
import GhosttyVt
import MetalKit

/// What the terminal view asks its host to do.
@MainActor
public protocol TerminalViewDelegate: AnyObject {
    /// Bytes for the program: a key the user typed while the terminal itself has focus.
    func terminalView(_ view: TerminalView, send data: Data)
    func terminalView(_ view: TerminalView, paste text: String)
    /// The grid that fits the view changed.
    func terminalView(_ view: TerminalView, didResizeTo columns: Int, rows: Int, cellWidth: Int, cellHeight: Int)
    func terminalViewFocusChanged(_ view: TerminalView, focused: Bool)
}

/// A Metal view that draws a TerminalEngine and passes keys on to the program in it.
///
/// Keys go through the system's text input first (`NSTextInputClient`), so dead keys,
/// input methods and the emoji picker work as in any text view.
@MainActor
public final class TerminalView: MTKView, MTKViewDelegate {
    public weak var terminalDelegate: TerminalViewDelegate?
    public var engine: TerminalEngine? {
        didSet {
            // What was being composed was for the program that had the keyboard before.
            if engine !== oldValue {
                discardMarkedText()
                // So was what the mouse was in the middle of.
                press = nil
                middleIsPrograms = false
                programScrollRemainder = 0
                toolTip = nil
            }
            needsFullRedraw = true
            setNeedsDisplay(bounds)
        }
    }

    /// Padding around the grid, in points.
    public var contentInsets = NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 14) {
        didSet { relayoutGrid() }
    }

    /// When false, the host decides the grid size (see `setGrid`) instead of the view's bounds.
    public var sizesGridToBounds = true

    /// Draw only the rows the program has written so far (`TerminalEngine.writtenRows`),
    /// not the whole grid: the running command's block is as tall as its output.
    public var showsWrittenRowsOnly = false { didSet { if showsWrittenRowsOnly != oldValue { setNeedsDisplay(bounds) } } }

    /// Inside a scroll view: wheel events go to it instead of scrolling the terminal.
    public var forwardsScrolling = false

    /// Hide the terminal cursor (while the native prompt has the input).
    public var showsCursor = true { didSet { if showsCursor != oldValue { needsFullRedraw = true; setNeedsDisplay(bounds) } } }

    /// Clear color behind the grid; nil draws the terminal's own background.
    public var backgroundOverride: NSColor? { didSet { setNeedsDisplay(bounds) } }

    public var font: NSFont = .monospacedSystemFont(ofSize: 13, weight: .regular) {
        didSet { rebuildRenderer() }
    }

    public private(set) var gridSize = (columns: 0, rows: 0)
    public var cellSize: CGSize { renderer?.atlas.metrics.pointSize ?? CGSize(width: 8, height: 16) }

    private var renderer: TerminalRenderer?
    private var needsFullRedraw = true
    private var lastFrame: TerminalFrame?

    public init() {
        let device = MTLCreateSystemDefaultDevice()
        super.init(frame: .zero, device: device)
        colorPixelFormat = .bgra8Unorm
        framebufferOnly = true
        isPaused = true
        enableSetNeedsDisplay = true
        wantsLayer = true
        layer?.isOpaque = false
        delegate = self
        rebuildRenderer()
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private var scale: CGFloat { window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2 }

    private func rebuildRenderer() {
        guard let device else { return }
        renderer = TerminalRenderer(device: device, font: font, scale: scale)
        relayoutGrid()
        needsFullRedraw = true
        setNeedsDisplay(bounds)
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        rebuildRenderer()
    }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        relayoutGrid()
    }

    /// Size the grid explicitly (when `sizesGridToBounds` is false).
    public func setGrid(columns: Int, rows: Int) {
        guard let renderer, columns > 0, rows > 0, (columns, rows) != gridSize else { return }
        gridSize = (columns, rows)
        let m = renderer.atlas.metrics
        terminalDelegate?.terminalView(self, didResizeTo: columns, rows: rows, cellWidth: m.width, cellHeight: m.height)
    }

    private func relayoutGrid() {
        guard let renderer else { return }
        renderer.padding = SIMD2(Float(contentInsets.left * scale), Float(contentInsets.top * scale))
        guard sizesGridToBounds else { return }
        let m = renderer.atlas.metrics
        let s = scale
        let usableW = bounds.width - contentInsets.left - contentInsets.right
        let usableH = bounds.height - contentInsets.top - contentInsets.bottom
        let cols = max(2, Int(usableW * s) / max(m.width, 1))
        let rows = max(1, Int(usableH * s) / max(m.height, 1))
        guard bounds.width > 0, bounds.height > 0, (cols, rows) != gridSize else { return }
        gridSize = (cols, rows)
        terminalDelegate?.terminalView(self, didResizeTo: cols, rows: rows, cellWidth: m.width, cellHeight: m.height)
    }

    /// Ask for a redraw after the engine changed.
    public func refresh() {
        setNeedsDisplay(bounds)
    }

    // MARK: Drawing

    public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        needsFullRedraw = true
    }

    /// The engine's viewport, as up to date as the engine is.
    private func currentFrame() -> TerminalFrame? {
        guard let engine else { return nil }
        if let frame = engine.frame(force: needsFullRedraw) { lastFrame = frame }
        needsFullRedraw = false
        return lastFrame
    }

    public func draw(in view: MTKView) {
        guard let renderer, var frame = currentFrame() else { return }
        // Text being composed isn't the program's yet: it is drawn over the cells at the cursor.
        if let layout = frame.layout(of: marked) {
            frame = frame.showing(layout)
            // Output or scrolling may have moved it: the input system's windows follow.
            inputContext?.invalidateCharacterCoordinates()
        }
        if !showsCursor { frame.cursor.visible = false }
        renderer.cursorFocused = window?.isKeyWindow == true && window?.firstResponder === self
        let bg = backgroundOverride?.usingColorSpace(.sRGB)
        let clear = bg.map { MTLClearColor(red: $0.redComponent, green: $0.greenComponent, blue: $0.blueComponent, alpha: $0.alphaComponent) }
            ?? MTLClearColor(red: Double(frame.background.r) / 255, green: Double(frame.background.g) / 255,
                             blue: Double(frame.background.b) / 255, alpha: 1)
        renderer.drawsBackground = backgroundOverride == nil
        renderer.rowWindow = showsWrittenRowsOnly ? engine?.writtenRows.map { 0..<$0 } : nil
        renderer.draw(frame: frame, in: self, clear: clear)
    }

    public override var isFlipped: Bool { true }

    // MARK: Focus

    public override var acceptsFirstResponder: Bool { true }

    public override func becomeFirstResponder() -> Bool {
        needsFullRedraw = true
        setNeedsDisplay(bounds)
        terminalDelegate?.terminalViewFocusChanged(self, focused: true)
        return true
    }

    public override func resignFirstResponder() -> Bool {
        discardMarkedText()
        needsFullRedraw = true
        setNeedsDisplay(bounds)
        terminalDelegate?.terminalViewFocusChanged(self, focused: false)
        return true
    }

    // MARK: Keyboard

    /// What the text input system made of a key that `keyDown` is handling.
    private struct KeyInterpretation {
        /// The text it typed, after any composition; nil when it typed none.
        var text: String?
        /// It named a command for the key (Return, an arrow, …).
        var isCommand = false
    }
    /// One for each `keyDown` under way: more than one if handling a key leads to another.
    private var interpretations: [KeyInterpretation] = []

    public override func keyDown(with event: NSEvent) {
        key(event) { interpretKeyEvents([event]) }
    }

    /// Handle a key press. `interpret` hands the key to the text input system, which
    /// answers through `NSTextInputClient` (in tests, a stand-in for an input method does).
    func key(_ event: NSEvent, interpretedBy interpret: () -> Void) {
        if engine?.scrollbar.isAtBottom == false || scrollFraction != 0 { scrollToBottom() }
        guard let engine else { return }
        // Typing is for the program: what was selected in its output no longer is.
        clearSelection()
        // Option as Meta: the program gets alt and the key. It is never part of a composition.
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.option) && !TerminalEngine.optionComposes {
            send(engine.encode(event))
            return
        }
        let wasComposing = !marked.isEmpty
        interpretations.append(KeyInterpretation())
        interpret()
        let key = interpretations.removeLast()

        if wasComposing {
            // The key was the composition's. What it committed is text of its own, not
            // this key's (an input method's ⌃M must not send the text as ⌃M's), and the
            // key follows only if the input system also passed it on as a command.
            // A lone control character is the key the input method used up, not text.
            if let text = key.text, let first = text.unicodeScalars.first, text.unicodeScalars.count > 1 || first.value >= 0x20 {
                send(engine.encode(text: text))
                if key.isCommand { send(engine.encode(event)) }
            } else {
                // It changed the composition or ended it with nothing typed (Backspace
                // or Escape on a pending accent): the program isn't to see it.
                send(engine.encode(event, composing: true))
            }
        } else if let text = key.text {
            // The text the key typed. Half a character (see `insertText`) sends nothing yet.
            if !text.isEmpty { send(engine.encode(event, text: text)) }
        } else {
            // No text: the key itself (Return, an arrow, ⌃C, and keys the input system
            // says nothing about), unless it began a composition.
            send(engine.encode(event, composing: !marked.isEmpty))
        }
    }

    private func send(_ data: Data?) {
        if let data, !data.isEmpty { terminalDelegate?.terminalView(self, send: data) }
    }

    public override func keyUp(with event: NSEvent) {
        send(engine?.encode(event))
    }

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
        // Let ⌘ shortcuts reach the menu; send ctrl combos (⌃C, ⌃D…) to the program, except
        // the ones a menu command has (⌃Tab for the next tab): those are the menu's.
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.control) && !flags.contains(.command) {
            if NSApp.mainMenu?.performKeyEquivalent(with: event) != true { keyDown(with: event) }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    @objc public func paste(_ sender: Any?) {
        if let text = NSPasteboard.general.string(forType: .string) {
            clearSelection()
            terminalDelegate?.terminalView(self, paste: text)
        }
    }

    // MARK: Text input

    /// The text being composed. The program hasn't been sent it: it is only drawn at the cursor.
    private var marked = MarkedText() {
        didSet { if marked != oldValue { setNeedsDisplay(bounds) } }
    }

    /// Drop what is being composed, and tell the input system it is gone.
    private func discardMarkedText() {
        guard !marked.isEmpty else { return }
        marked = MarkedText()
        inputContext?.discardMarkedText()
    }

    /// Text from the input system for the program: part of the key being handled, or,
    /// when no key typed it (the emoji picker, dictation), sent at once.
    private func commit(_ text: String) {
        guard !text.isEmpty else { return }
        if let key = interpretations.indices.last {
            interpretations[key].text = (interpretations[key].text ?? "") + text
        } else {
            if engine?.scrollbar.isAtBottom == false || scrollFraction != 0 { scrollToBottom() }
            clearSelection()
            send(engine?.encode(text: text))
        }
    }

    private static func string(_ text: Any) -> NSString {
        (text as? NSAttributedString)?.string as NSString? ?? text as? NSString ?? ""
    }

    /// The first half of a character outside Unicode's basic plane, waiting for the
    /// second: Unicode Hex Input inserts such a character as two UTF-16 units, one at a time.
    private var leadSurrogate: unichar?

    /// Inserted text as whole characters: half a character is kept until its other half
    /// comes, and gives "" until then. A second half with no first is dropped.
    private func wholeCharacters(_ text: NSString) -> String {
        guard text.length == 1, UTF16.isLeadSurrogate(text.character(at: 0)) || UTF16.isTrailSurrogate(text.character(at: 0)) else {
            leadSurrogate = nil
            return text as String
        }
        let unit = text.character(at: 0)
        if UTF16.isLeadSurrogate(unit) {
            leadSurrogate = unit
            // The key being handled typed this half: it is not to be sent as a key.
            if let key = interpretations.indices.last, interpretations[key].text == nil { interpretations[key].text = "" }
            return ""
        }
        defer { leadSurrogate = nil }
        return leadSurrogate.map { String(decoding: [$0, unit], as: UTF16.self) } ?? ""
    }

    /// The part of `range` that lies in the marked text (the input system also asks for
    /// ranges that don't).
    private func markedPart(of range: NSRange) -> NSRange? {
        guard range.location <= marked.length else { return nil }
        return NSRange(location: range.location, length: min(range.length, marked.length - range.location))
    }

    /// The cells of the viewport `range` of the marked text takes, in the view's
    /// coordinates; the cursor's cell when nothing is marked.
    func textInputRect(for range: NSRange) -> NSRect {
        guard let frame = currentFrame(), frame.cursor.isInViewport else {
            return rect(row: 0, columns: 0..<0)
        }
        guard let layout = frame.layout(of: marked) else {
            return rect(row: frame.cursor.y, columns: frame.cursor.x..<frame.cursor.x + 1)
        }
        // For a range outside the marked text: the place of its caret.
        let columns = markedPart(of: range).map(layout.columns(for:)) ?? layout.caretColumn..<layout.caretColumn
        return rect(row: layout.row, columns: columns.clamped(to: 0..<frame.columns))
    }

    /// Cells of a viewport row, in the view's coordinates.
    private func rect(row: Int, columns: Range<Int>) -> NSRect {
        let cell = cellSize
        let top = CGFloat(renderer?.rowWindow?.lowerBound ?? 0) + scrollFraction
        return NSRect(x: contentInsets.left + CGFloat(columns.lowerBound) * cell.width,
                      y: contentInsets.top + (CGFloat(row) - top) * cell.height,
                      width: CGFloat(columns.count) * cell.width, height: cell.height)
    }

    // MARK: Links

    /// Called with a web address in the output that was clicked.
    public var onLinkClick: ((URL) -> Void)?
    private var linkTracking: NSTrackingArea?

    /// The row (of the viewport) and the column of the cell at a point of the view, which
    /// may be outside the grid.
    private func cell(at point: NSPoint) -> (row: Int, column: Int) {
        let position = gridPosition(of: point)
        return (Int((position.y / cellSize.height).rounded(.down)), Int((position.x / cellSize.width).rounded(.down)))
    }

    /// A point of the view, counted from the top left corner of the viewport's first cell.
    private func gridPosition(of point: NSPoint) -> CGPoint {
        let top = CGFloat(renderer?.rowWindow?.lowerBound ?? 0) + scrollFraction
        return CGPoint(x: point.x - contentInsets.left, y: point.y - contentInsets.top + top * cellSize.height)
    }

    /// The web address at a point of the view, if there is one: the one the program put
    /// behind the text there, or else the one the text itself is.
    public func link(at point: NSPoint) -> URL? {
        target(at: point)?.url
    }

    /// The link at a point of the view, and whether its text says it goes elsewhere than it
    /// does: one like that opens only with ⌘.
    ///
    /// An address that was too long for its row and goes on in the next is one address:
    /// the rows of a line are read together.
    private func target(at point: NSPoint) -> (url: URL, misleads: Bool)? {
        let (viewportRow, column) = cell(at: point)
        let address = engine?.hyperlink(row: viewportRow, column: column)
        let hidden = address.flatMap(LinkFinder.url(behind:))
        if address != nil, hidden == nil { return nil }
        guard let frame = lastFrame else { return nil }
        let row = viewportRow - frame.firstRow
        guard frame.cells.indices.contains(row), frame.cells[row].indices.contains(column),
              address != nil || !frame.cells[row][column].isBlank else { return nil }
        // The line the row is part of: the rows before it that go on, and those it goes on in.
        func goesOn(_ row: Int) -> Bool { frame.wraps.indices.contains(row) && frame.wraps[row] }
        var first = row, last = row
        while first > 0, goesOn(first - 1) { first -= 1 }
        while last + 1 < frame.cells.count, goesOn(last) { last += 1 }
        // The line as text, where in it each cell's character starts, and which is the clicked one.
        var text = ""
        var starts: [(row: Int, column: Int, at: Int)] = []
        var clicked = 0
        for index in first...last {
            for (x, cell) in frame.cells[index].enumerated() {
                if index == row, x == column { clicked = starts.count }
                starts.append((index + frame.firstRow, x, text.utf16.count))
                text += cell.isBlank ? " " : cell.text
            }
        }
        let written = LinkFinder.links(in: text)
        func behind(_ cell: Int) -> String? { engine?.hyperlink(row: starts[cell].row, column: starts[cell].column) }
        guard let hidden else {
            // (An address the program linked a part of itself is not one to open as it is written.)
            guard let link = written.first(where: { NSLocationInRange(starts[clicked].at, $0.range) }),
                  !starts.indices.contains(where: { NSLocationInRange(starts[$0].at, link.range) && behind($0) != nil }) else { return nil }
            return (link.url, false)
        }
        guard !written.isEmpty else { return (hidden, false) }
        // All of the text the program put the address behind.
        var from = clicked, to = clicked + 1
        while from > 0, behind(from - 1) == address { from -= 1 }
        while to < starts.count, behind(to) == address { to += 1 }
        let end = to < starts.count ? starts[to].at : text.utf16.count
        let range = NSRange(location: starts[from].at, length: end - starts[from].at)
        return (hidden, LinkFinder.misleads(hidden, at: range, written: written))
    }

    // MARK: Mouse

    /// Whose a press of the left button is, until the button comes up again.
    private enum Press {
        /// The program's, which asked for the mouse.
        case program
        /// Ours: it selects text when the mouse moves, and opens the link it is on when not.
        /// Until it has moved a little from where it went down on a link it is still a click:
        /// a hand is never quite still.
        case selection(link: URL?, from: NSPoint, isDrag: Bool)
        /// Ours, on a link the program would otherwise have been told of.
        case link(URL)
    }
    private var press: Press?
    /// The middle button went down for the program, which is to hear of it until it comes up.
    private var middleIsPrograms = false
    /// How far the pointer moves on a link, in points, before that is a drag.
    private static let dragDistance: CGFloat = 4

    /// A program that asked for the mouse gets it, but for what is held to keep it from
    /// the program: ⇧ to select text here, ⌘ to open a link.
    private func isProgram(_ flags: NSEvent.ModifierFlags) -> Bool {
        engine?.wantsMouse == true && !flags.contains(.shift)
    }

    /// The size of a cell in pixels.
    private var cellPixels: (width: Int, height: Int) {
        guard let metrics = renderer?.atlas.metrics else { return (0, 0) }
        return (metrics.width, metrics.height)
    }

    /// Where an event is, in pixels from the top left corner of the grid.
    private func pixels(of event: NSEvent) -> CGPoint {
        let position = gridPosition(of: convert(event.locationInWindow, from: nil))
        let size = cellSize, pixels = cellPixels
        return CGPoint(x: position.x / size.width * CGFloat(pixels.width), y: position.y / size.height * CGFloat(pixels.height))
    }

    private func report(_ action: TerminalEngine.MouseAction, _ button: TerminalEngine.MouseButton?, _ event: NSEvent) {
        send(engine?.encode(mouse: action, button: button, at: pixels(of: event), cell: cellPixels, flags: event.modifierFlags))
    }

    private func selectionChanged() {
        needsFullRedraw = true
        setNeedsDisplay(bounds)
    }

    private func clearSelection() {
        guard let engine, engine.hasSelection else { return }
        engine.clearSelection()
        selectionChanged()
    }

    /// A drag in the terminal selects its text: it never moves the window.
    public override var mouseDownCanMoveWindow: Bool { false }

    public override func mouseDown(with event: NSEvent) {
        press = nil
        // (A right click, made with ⌃: the menu is the host's.)
        guard let engine, !event.modifierFlags.contains(.control) else { return super.mouseDown(with: event) }
        let point = convert(event.locationInWindow, from: nil)
        let link = target(at: point)
        if let link, event.modifierFlags.contains(.command) {
            press = .link(link.url)
        } else if isProgram(event.modifierFlags) {
            press = .program
            clearSelection()
            report(.press, .left, event)
        } else {
            press = .selection(link: link?.misleads == true ? nil : link?.url, from: point, isDrag: false)
            engine.beginSelection(at: pixels(of: event), cell: cellPixels, time: event.timestamp, repeatInterval: NSEvent.doubleClickInterval)
            selectionChanged()
        }
    }

    public override func mouseDragged(with event: NSEvent) {
        switch press {
        case .program:
            report(.motion, .left, event)
        case .selection(let link, let from, let isDrag):
            if link != nil, !isDrag {
                let point = convert(event.locationInWindow, from: nil)
                guard hypot(point.x - from.x, point.y - from.y) > Self.dragDistance else { return }
                press = .selection(link: link, from: from, isDrag: true)
            }
            // Past the top or the bottom: what is there comes into view.
            if forwardsScrolling {
                autoscroll(with: event)
            } else if engine?.isAlternateScreen == false {
                let y = convert(event.locationInWindow, from: nil).y
                if y < 0 { scroll(byRows: 1) } else if y > bounds.height { scroll(byRows: -1) }
            }
            engine?.extendSelection(to: pixels(of: event), cell: cellPixels, rectangle: event.modifierFlags.contains(.option))
            selectionChanged()
        case .link:
            break
        case nil:
            super.mouseDragged(with: event)
        }
    }

    public override func mouseUp(with event: NSEvent) {
        defer { press = nil }
        // A click on a link is going down on it and coming up on the same one.
        func click(_ pressed: URL) {
            if link(at: convert(event.locationInWindow, from: nil)) == pressed { onLinkClick?(pressed) }
        }
        switch press {
        case .program:
            report(.release, .left, event)
        case .selection(let link, _, _):
            engine?.endSelection()
            if let link, engine?.hasSelection != true { click(link) }
        case .link(let link):
            click(link)
        case nil:
            super.mouseUp(with: event)
        }
    }

    public override func otherMouseDown(with event: NSEvent) {
        guard event.buttonNumber == 2, isProgram(event.modifierFlags) else { return super.otherMouseDown(with: event) }
        middleIsPrograms = true
        report(.press, .middle, event)
    }

    public override func otherMouseDragged(with event: NSEvent) {
        guard event.buttonNumber == 2, middleIsPrograms else { return super.otherMouseDragged(with: event) }
        report(.motion, .middle, event)
    }

    public override func otherMouseUp(with event: NSEvent) {
        guard event.buttonNumber == 2, middleIsPrograms else { return super.otherMouseUp(with: event) }
        middleIsPrograms = false
        report(.release, .middle, event)
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let linkTracking { removeTrackingArea(linkTracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        linkTracking = area
    }

    public override func mouseMoved(with event: NSEvent) {
        // (The pointer is followed also where something else lies over the view: a pane without
        // the keyboard is covered. What a click there wouldn't reach, a move doesn't either.)
        guard isOnTop(at: event.locationInWindow) else {
            toolTip = nil
            return
        }
        showPointer(at: convert(event.locationInWindow, from: nil), flags: event.modifierFlags)
        if isProgram(event.modifierFlags) { report(.motion, nil, event) }
    }

    /// Whether a click at a point of the window would be this view's.
    private func isOnTop(at point: NSPoint) -> Bool {
        guard let content = window?.contentView else { return false }
        return content.hitTest(content.superview?.convert(point, from: nil) ?? point) === self
    }

    /// ⌘ makes a link one to click while the program has the mouse.
    public override func flagsChanged(with event: NSEvent) {
        super.flagsChanged(with: event)
        guard let window, window.isKeyWindow else { return }
        let location = window.mouseLocationOutsideOfEventStream
        if isOnTop(at: location) { showPointer(at: convert(location, from: nil), flags: event.modifierFlags) }
    }

    /// Over a link that a click opens the pointer is a hand, as over a link anywhere, and
    /// over text a drag selects it is the text pointer. Resting on a link says where it
    /// goes (its text may not) and how to open it when a click alone doesn't.
    private func showPointer(at point: NSPoint, flags: NSEvent.ModifierFlags) {
        let link = target(at: point)
        let isPrograms = isProgram(flags)
        let needsCommand = isPrograms || link?.misleads == true
        let tip = link.map { LinkFinder.tip(for: $0.url, needsCommand: needsCommand) }
        if toolTip != tip { toolTip = tip }
        if link != nil, !needsCommand || flags.contains(.command) {
            NSCursor.pointingHand.set()
        } else {
            (isPrograms ? NSCursor.arrow : NSCursor.iBeam).set()
        }
    }

    public override func mouseExited(with event: NSEvent) {
        NSCursor.arrow.set()
    }

    // MARK: Copying

    @objc public func copy(_ sender: Any?) { copySelection(to: .general) }

    func copySelection(to pasteboard: NSPasteboard) {
        guard let text = engine?.selectedText, !text.isEmpty else { return }
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    // MARK: Scrolling

    /// Sub-row part of the scroll position, in rows (0..<1).
    public private(set) var scrollFraction: CGFloat = 0
    /// Called when the view has been put in a window (or taken out of one).
    public var onWindowChange: (() -> Void)?

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onWindowChange?()
    }

    /// Called when the appearance the view is shown in changed (light or dark).
    public var onAppearanceChange: (() -> Void)?

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChange?()
    }
    /// Part of a row scrolled that the program hasn't been told of yet.
    private var programScrollRemainder: CGFloat = 0

    /// Jump to the newest output.
    public func scrollToBottom() {
        engine?.scrollToBottom()
        setScrollFraction(0)
        setNeedsDisplay(bounds)
    }

    private func setScrollFraction(_ f: CGFloat) {
        guard f != scrollFraction else { return }
        scrollFraction = f
        renderer?.scrollFraction = Float(f)
    }

    /// The most rows a program is told of for one turn of the wheel.
    private static let mostScrollSteps = 20

    /// Whole rows of what has been scrolled for the program.
    private func programScrollSteps(adding deltaRows: CGFloat) -> Int {
        programScrollRemainder += deltaRows
        let steps = Int(programScrollRemainder)
        programScrollRemainder -= CGFloat(steps)
        return min(max(steps, -Self.mostScrollSteps), Self.mostScrollSteps)
    }

    public override func scrollWheel(with event: NSEvent) {
        if isProgram(event.modifierFlags) {
            // The program has the mouse, and its wheel: a notch is a turn of it, however
            // little macOS makes of one that is turned slowly.
            let delta = event.scrollingDeltaY
            let steps = if event.hasPreciseScrollingDeltas {
                programScrollSteps(adding: delta / max(cellSize.height, 1))
            } else {
                delta == 0 ? 0 : Int(min(max(abs(delta), 1), CGFloat(Self.mostScrollSteps))) * (delta > 0 ? 1 : -1)
            }
            for _ in 0..<abs(steps) { report(.press, steps > 0 ? .wheelUp : .wheelDown, event) }
            return
        }
        if forwardsScrolling && engine?.isAlternateScreen != true {
            nextResponder?.scrollWheel(with: event)
            return
        }
        let rowHeight = max(cellSize.height, 1)
        let deltaRows = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY / rowHeight : event.scrollingDeltaY * 3
        scroll(byRows: deltaRows)
    }

    /// Scroll toward older output by `deltaRows` (fractions allowed).
    public func scroll(byRows deltaRows: CGFloat) {
        guard let engine else { return }

        if engine.isAlternateScreen {
            // Full-screen programs scroll with arrow keys, like most terminals do.
            let steps = programScrollSteps(adding: deltaRows)
            for _ in 0..<abs(steps) { send(engine.encode(key: steps > 0 ? .arrowUp : .arrowDown)) }
            return
        }

        let bar = engine.scrollbar
        let maxTop = CGFloat(max(0, bar.total - bar.visible))
        var pos = CGFloat(bar.offset) + scrollFraction - deltaRows
        pos = min(max(pos, 0), maxTop)
        let row = pos.rounded(.down)
        if Int(row) != bar.offset { engine.scroll(toRow: Int(row)) }
        setScrollFraction(pos - row)
        setNeedsDisplay(bounds)
    }
}

// MARK: - Menu

extension TerminalView: NSMenuItemValidation {
    /// There is something to copy only when text is selected. (With nothing selected ⌘C
    /// stays the program's, which may have a selection of its own.)
    public func validateMenuItem(_ item: NSMenuItem) -> Bool {
        item.action == #selector(copy(_:)) ? engine?.hasSelection == true : true
    }
}

// MARK: - Rows written so far

extension TerminalEngine {
    /// How many of the terminal's rows the program has written to: those down to the last
    /// one that holds anything, or to the cursor's when that is further down (less the
    /// cursor's own row while nothing is on it: the cursor waits at its start, and its cells
    /// are blank), unless it is all there is. A program that goes back up to write over
    /// what it printed (progress of several lines) still has all of it counted.
    ///
    /// It is asked of the terminal itself (where its cursor is and what its rows' cells
    /// hold), not of a frame: no frame is made or used up for it. And it is what the
    /// terminal holds now, not the most it ever held: a cleared screen counts as cleared.
    public var writtenRows: Int? {
        guard let terminal else { return nil }
        var row: UInt16 = 0, column: UInt16 = 0
        guard ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_CURSOR_Y, &row) == GHOSTTY_SUCCESS,
              ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_CURSOR_X, &column) == GHOSTTY_SUCCESS else { return nil }
        var last = Int(row)
        // Anything below the cursor: the program wrote there and came back up.
        if let below = (last + 1..<max(rows, last + 1)).last(where: { !isBlank(row: $0) }) {
            last = below
        } else if last > 0, column == 0, isBlank(row: last) {
            last -= 1
        }
        return last + 1
    }

    /// Whether a row of the terminal's active area holds nothing but blanks.
    private func isBlank(row: Int) -> Bool {
        guard let terminal else { return true }
        for column in 0..<columns {
            var point = GhosttyPoint()
            point.tag = GHOSTTY_POINT_TAG_ACTIVE
            point.value.coordinate = GhosttyPointCoordinate(x: UInt16(column), y: UInt32(row))
            var ref = GhosttyGridRef()
            var cell: GhosttyCell = 0
            guard ghostty_terminal_grid_ref(terminal, point, &ref) == GHOSTTY_SUCCESS,
                  ghostty_grid_ref_cell(&ref, &cell) == GHOSTTY_SUCCESS else { continue }
            var codepoint: UInt32 = 0
            ghostty_cell_get(cell, GHOSTTY_CELL_DATA_CODEPOINT, &codepoint)
            if codepoint != 0, codepoint != 32 { return false }
        }
        return true
    }
}

// MARK: - NSTextInputClient

/// The view shows the input system one piece of text: what is being composed. Nothing else
/// is in it to select or replace: what has been typed belongs to the program.
extension TerminalView: @MainActor NSTextInputClient {
    /// Inserted text takes the place of what was being composed. `replacementRange` can
    /// only mean that marked text: nothing else is in the view to replace. (The accent
    /// menu would ask to replace a letter already typed; press-and-hold is turned off for
    /// the whole app, as terminals do to keep key repeat, so that never comes up.)
    public func insertText(_ string: Any, replacementRange: NSRange) {
        marked = MarkedText()
        commit(wholeCharacters(Self.string(string)))
    }

    public func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        let text = Self.string(string) as String
        let length = text.utf16.count
        let location = min(selectedRange.location, length)
        marked = MarkedText(text: text, selection: NSRange(location: location, length: min(selectedRange.length, length - location)))
    }

    /// The input system ends the composition as it stands: what was marked is typed.
    public func unmarkText() {
        let text = marked.text
        marked = MarkedText()
        commit(text)
    }

    public func hasMarkedText() -> Bool { !marked.isEmpty }

    public func markedRange() -> NSRange {
        marked.isEmpty ? NSRange(location: NSNotFound, length: 0) : NSRange(location: 0, length: marked.length)
    }

    public func selectedRange() -> NSRange {
        marked.isEmpty ? NSRange(location: NSNotFound, length: 0) : marked.selection
    }

    public func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        guard let actual = markedPart(of: range), actual.length > 0 else { return nil }
        actualRange?.pointee = actual
        return NSAttributedString(string: (marked.text as NSString).substring(with: actual), attributes: [.font: font])
    }

    /// Marked text is drawn one way (underlined): no attribute of the input system's changes it.
    public func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }

    /// In screen coordinates: where the input system puts its own windows (an input
    /// method's candidates, the emoji picker).
    public func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        if let actual = markedPart(of: range) { actualRange?.pointee = actual }
        let rect = convert(textInputRect(for: range), to: nil)
        return window?.convertToScreen(rect) ?? rect
    }

    public func characterIndex(for point: NSPoint) -> Int {
        guard let window, let frame = currentFrame(), let layout = frame.layout(of: marked) else { return NSNotFound }
        let location = convert(window.convertPoint(fromScreen: point), from: nil)
        let row = rect(row: layout.row, columns: 0..<frame.columns)
        guard row.contains(location) else { return NSNotFound }
        return layout.utf16Index(atColumn: Int((location.x - row.minX) / cellSize.width)) ?? NSNotFound
    }

    /// The terminal has no editing commands of its own to perform. A command only tells
    /// `keyDown` that the input system passed the key on (which matters after a composition).
    public override func doCommand(by selector: Selector) {
        if let key = interpretations.indices.last { interpretations[key].isCommand = true }
    }
}
