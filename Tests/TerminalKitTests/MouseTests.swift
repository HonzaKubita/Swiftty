import AppKit
import Foundation
import Testing
@testable import TerminalKit

/// Stands in for the pane: keeps what the view sends to the program.
@MainActor
private final class Host: TerminalViewDelegate {
    var sent = ""
    func terminalView(_ view: TerminalView, send data: Data) { sent += String(decoding: data, as: UTF8.self) }
    func terminalView(_ view: TerminalView, paste text: String) {}
    func terminalView(_ view: TerminalView, didResizeTo columns: Int, rows: Int, cellWidth: Int, cellHeight: Int) {}
    func terminalViewFocusChanged(_ view: TerminalView, focused: Bool) {}
}

/// The view as the mouse drives it, with made-up events: in a window that is never shown,
/// so that the events' places are turned into the view's as they are in the app.
@MainActor
struct MouseTests {
    private let view = TerminalView()
    private let engine: TerminalEngine
    private let host = Host()
    private let window: NSWindow
    private let clicked = Clicked()

    private final class Clicked { var links: [String] = [] }

    /// What a program sends to hear of presses, drags and every move, written the SGR way.
    private static let wantsMouse = "\u{1b}[?1003h\u{1b}[?1006h"

    init() throws {
        engine = try TerminalEngine(columns: 40, rows: 6)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        view.engine = engine
        view.terminalDelegate = host
        view.frame = NSRect(x: 0, y: 0, width: 600, height: 300)
        window.contentView?.addSubview(view)
        let clicked = clicked
        view.onLinkClick = { clicked.links.append($0.absoluteString) }
    }

    private func write(_ text: String) {
        engine.write(Data(text.utf8))
        // (Has the view take in what is on the screen now, as drawing it does.)
        _ = view.textInputRect(for: NSRange(location: 0, length: 0))
    }

    private func mouse(_ type: NSEvent.EventType, row: Int, column: Int, flags: NSEvent.ModifierFlags = [], time: TimeInterval = 100,
                       part: CGFloat = 0.5) throws -> NSEvent {
        let point = NSPoint(x: view.contentInsets.left + (CGFloat(column) + part) * view.cellSize.width,
                            y: view.contentInsets.top + (CGFloat(row) + 0.5) * view.cellSize.height)
        return try #require(NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: flags, timestamp: time,
                                               windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }

    private func click(row: Int, column: Int, flags: NSEvent.ModifierFlags = [], time: TimeInterval = 100) throws {
        view.mouseDown(with: try mouse(.leftMouseDown, row: row, column: column, flags: flags, time: time))
        view.mouseUp(with: try mouse(.leftMouseUp, row: row, column: column, flags: flags, time: time + 0.05))
    }

    private func drag(from: (Int, Int), to: (Int, Int), flags: NSEvent.ModifierFlags = []) throws {
        view.mouseDown(with: try mouse(.leftMouseDown, row: from.0, column: from.1, flags: flags, part: 0.1))
        view.mouseDragged(with: try mouse(.leftMouseDragged, row: to.0, column: to.1, flags: flags, part: 0.9))
        view.mouseUp(with: try mouse(.leftMouseUp, row: to.0, column: to.1, flags: flags, part: 0.9))
    }

    // MARK: The program's

    @Test func aProgramThatAskedForTheMouseHearsOfIt() throws {
        write(Self.wantsMouse + "some text")
        try click(row: 2, column: 4)
        #expect(host.sent == "\u{1b}[<0;5;3M\u{1b}[<0;5;3m")
        host.sent = ""
        try drag(from: (0, 0), to: (1, 6))
        #expect(host.sent == "\u{1b}[<0;1;1M\u{1b}[<32;7;2M\u{1b}[<0;7;2m")
        #expect(!engine.hasSelection)
        host.sent = ""
        view.mouseMoved(with: try mouse(.mouseMoved, row: 3, column: 3))
        #expect(host.sent == "\u{1b}[<35;4;4M")
    }

    @Test func aCoveredTerminalDoesNotFollowThePointer() throws {
        write(Self.wantsMouse + "some text")
        let cover = NSView(frame: view.frame)
        window.contentView?.addSubview(cover)
        view.mouseMoved(with: try mouse(.mouseMoved, row: 3, column: 3))
        #expect(host.sent.isEmpty)
        cover.removeFromSuperview()
        view.mouseMoved(with: try mouse(.mouseMoved, row: 3, column: 3))
        #expect(host.sent == "\u{1b}[<35;4;4M")
    }

    @Test func aProgramHearsOnlyWhatItAskedFor() throws {
        // Presses, not moves.
        write("\u{1b}[?1000h\u{1b}[?1006h")
        try drag(from: (0, 0), to: (1, 6))
        #expect(host.sent == "\u{1b}[<0;1;1M\u{1b}[<0;7;2m")
        // And nothing when it no longer wants the mouse.
        host.sent = ""
        write("\u{1b}[?1000l")
        try click(row: 1, column: 1)
        view.mouseMoved(with: try mouse(.mouseMoved, row: 3, column: 3))
        #expect(host.sent.isEmpty)
    }

    @Test func theWheelIsTheProgramsToo() throws {
        func wheel(_ lines: Int32) throws -> NSEvent {
            let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: lines, wheel2: 0, wheel3: 0))
            return try #require(NSEvent(cgEvent: event))
        }
        write("\u{1b}[?1049h" + Self.wantsMouse)
        view.scrollWheel(with: try wheel(1))
        #expect(host.sent.hasPrefix("\u{1b}[<64;") && host.sent.hasSuffix("M"))
        host.sent = ""
        view.scrollWheel(with: try wheel(-1))
        #expect(host.sent.hasPrefix("\u{1b}[<65;"))
        // One that didn't ask for the mouse gets arrow keys, as before.
        host.sent = ""
        write("\u{1b}[?1003l")
        view.scrollWheel(with: try wheel(1))
        #expect(host.sent.hasPrefix("\u{1b}[A"))
    }

    @Test func aSlowTurnOfTheWheelIsAStep() throws {
        func wheel(_ delta: Double) throws -> NSEvent {
            let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: delta > 0 ? 1 : -1, wheel2: 0, wheel3: 0))
            event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: delta)
            return try #require(NSEvent(cgEvent: event))
        }
        write("\u{1b}[?1049h" + Self.wantsMouse)
        let up = try wheel(0.1)
        #expect(!up.hasPreciseScrollingDeltas && up.scrollingDeltaY > 0 && up.scrollingDeltaY < 1)
        view.scrollWheel(with: up)
        #expect(host.sent.hasPrefix("\u{1b}[<64;") && host.sent.count(where: { $0 == "M" }) == 1)
        host.sent = ""
        view.scrollWheel(with: try wheel(-0.1))
        #expect(host.sent.hasPrefix("\u{1b}[<65;") && host.sent.count(where: { $0 == "M" }) == 1)
        host.sent = ""
        view.scrollWheel(with: try wheel(3))
        #expect(host.sent.count(where: { $0 == "M" }) == 3)
    }

    private func middle(_ type: CGEventType, flags: CGEventFlags = []) throws -> NSEvent {
        let event = try #require(CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: CGPoint(x: 50, y: 50), mouseButton: .center))
        event.flags = flags
        return try #require(NSEvent(cgEvent: event))
    }

    @Test func whoGotTheMiddleButtonGetsItsRelease() throws {
        write(Self.wantsMouse)
        view.otherMouseDown(with: try middle(.otherMouseDown))
        #expect(host.sent.hasPrefix("\u{1b}[<1;") && host.sent.hasSuffix("M"))
        host.sent = ""
        view.otherMouseUp(with: try middle(.otherMouseUp, flags: .maskShift))
        #expect(host.sent.hasSuffix("m"))
        // One that went down with ⇧ wasn't the program's, and neither is its release.
        host.sent = ""
        view.otherMouseDown(with: try middle(.otherMouseDown, flags: .maskShift))
        view.otherMouseUp(with: try middle(.otherMouseUp))
        #expect(host.sent.isEmpty)
    }

    @Test func anotherProgramDoesNotHearOfAPressItDidNotGet() throws {
        write(Self.wantsMouse)
        view.mouseDown(with: try mouse(.leftMouseDown, row: 0, column: 0))
        let next = try TerminalEngine(columns: 40, rows: 6)
        next.write(Data(Self.wantsMouse.utf8))
        view.engine = next
        host.sent = ""
        view.mouseUp(with: try mouse(.leftMouseUp, row: 0, column: 0))
        #expect(host.sent.isEmpty)
    }

    // MARK: Links

    private static let label = "see \u{1b}]8;;https://example.com/hidden\u{1b}\\Open in browser\u{1b}]8;;\u{1b}\\ now"

    @Test func aLinkBehindTextOpens() throws {
        write(Self.label)
        try click(row: 0, column: 5)
        // (A space in the text is part of the link.)
        try click(row: 0, column: 8, time: 200)
        try click(row: 0, column: 1, time: 300)
        #expect(clicked.links == ["https://example.com/hidden", "https://example.com/hidden"])
    }

    @Test func aLinkWrittenOutOpens() throws {
        write("go to https://example.com/a now")
        try click(row: 0, column: 10)
        #expect(clicked.links == ["https://example.com/a"])
    }

    @Test func onlyWebAddressesOpen() throws {
        for address in ["file:///etc/passwd", "someapp://do/it", "javascript:alert(1)", "https://", "not an address"] {
            write("\u{1b}[2J\u{1b}[H\u{1b}]8;;\(address)\u{1b}\\https://example.com\u{1b}]8;;\u{1b}\\")
            #expect(view.link(at: view.convert(try mouse(.mouseMoved, row: 0, column: 3).locationInWindow, from: nil)) == nil)
        }
    }

    @Test func withTheMouseTheProgramsALinkOpensWithCommand() throws {
        write(Self.wantsMouse + Self.label)
        try click(row: 0, column: 5)
        #expect(clicked.links.isEmpty && !host.sent.isEmpty)
        host.sent = ""
        try click(row: 0, column: 5, flags: .command)
        #expect(clicked.links == ["https://example.com/hidden"] && host.sent.isEmpty)
    }

    @Test(arguments: [(0.58, 0.62), (0.62, 0.58), (0.5, 0.6), (0.5, 0.7), (0.55, 0.75), (0.3, 0.7), (0.95, 1.05)])
    func aHandThatIsNotQuiteStillStillClicks(from: Double, to: Double) throws {
        write("https://example.com/a")
        view.mouseDown(with: try mouse(.leftMouseDown, row: 0, column: 3, part: from))
        view.mouseDragged(with: try mouse(.leftMouseDragged, row: 0, column: 3, part: to))
        view.mouseUp(with: try mouse(.leftMouseUp, row: 0, column: 3, part: to))
        #expect(clicked.links == ["https://example.com/a"])
        #expect(!engine.hasSelection)
    }

    private func link(column: Int) throws -> String? {
        view.link(at: view.convert(try mouse(.mouseMoved, row: 0, column: column).locationInWindow, from: nil))?.absoluteString
    }

    private static func linked(_ text: String, to address: String) -> String { "\u{1b}]8;;\(address)\u{1b}\\\(text)\u{1b}]8;;\u{1b}\\" }

    @Test func aLinkThatSaysItGoesElsewhereOpensOnlyWithCommand() throws {
        write(Self.linked("Log in at https://github.com/login", to: "https://evil.example"))
        // On the address, and on the words of the same link before it.
        for (column, time) in [(15, 100.0), (1, 200.0)] {
            try click(row: 0, column: column, time: time)
            #expect(clicked.links.isEmpty)
            view.mouseMoved(with: try mouse(.mouseMoved, row: 0, column: column))
            #expect(view.toolTip == "https://evil.example\n⌘-click to open")
        }
        try click(row: 0, column: 15, flags: .command, time: 300)
        #expect(clicked.links == ["https://evil.example"])
    }

    @Test func aLinkThatSaysWhereItGoesOpensWithAClick() throws {
        write(Self.linked("https://Example.com", to: "https://example.com/"))
        try click(row: 0, column: 10)
        #expect(clicked.links == ["https://example.com/"])
    }

    @Test func whatShowsWhereALinkGoes() throws {
        func shows(_ written: String, _ target: String) throws -> Bool {
            LinkFinder.shows(try #require(URL(string: written)), try #require(URL(string: target)))
        }
        #expect(try shows("https://example.com", "https://example.com/"))
        #expect(try shows("https://example.com/a?b=1", "https://example.com/a?b=1"))
        for target in ["http://github.com/a", "https://github.com.evil.example/a", "https://github.com@evil.example/a",
                       "https://github.com:8443/a", "https://github.com/a-evil/b", "https://github.com/a?b", "https://github.com/a/", "https://evil.example/https://github.com/a", "https://github.com/b"] {
            #expect(try !shows("https://github.com/a", target), "\(target)")
        }
    }

    @Test func anAddressTheProgramLinkedAPartOfIsNotALinkItself() throws {
        write("https://example.com" + Self.linked("/path", to: "https://example.com/other"))
        #expect(try link(column: 3) == nil)
        #expect(try link(column: 21) == "https://example.com/other")
    }

    @Test func draggingFromALinkSelectsInsteadOfOpening() throws {
        write("https://example.com/a")
        try drag(from: (0, 0), to: (0, 4))
        #expect(engine.selectedText == "https")
        #expect(clicked.links.isEmpty)
    }

    // MARK: Selection

    @Test func aDragSelectsText() throws {
        write("first line\r\nsecond line\r\nthird")
        try drag(from: (0, 6), to: (1, 5))
        #expect(engine.selectedText == "line\nsecond")
        #expect(host.sent.isEmpty)
        let frame = try #require(engine.frame(force: true))
        let row = frame.cells[-frame.firstRow]
        #expect(!row[5].selected && row[6].selected)
        // Backwards is the same text; a click selects nothing.
        try drag(from: (1, 0), to: (0, 6))
        #expect(engine.hasSelection)
        try click(row: 2, column: 2, time: 200)
        #expect(!engine.hasSelection)
    }

    @Test func copyPutsTheSelectionOnThePasteboard() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        write("some text")
        // (Nothing selected leaves what was copied before.)
        pasteboard.clearContents()
        pasteboard.setString("before", forType: .string)
        view.copySelection(to: pasteboard)
        #expect(pasteboard.string(forType: .string) == "before")
        try drag(from: (0, 0), to: (0, 3))
        view.copySelection(to: pasteboard)
        #expect(pasteboard.string(forType: .string) == "some")
    }

    @Test func textNoKeyTypedEndsTheSelection() throws {
        write("some text")
        try drag(from: (0, 0), to: (0, 3))
        view.insertText("dictated", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(!engine.hasSelection && host.sent == "dictated")
    }

    @Test func aWrappedLineIsCopiedAsOne() throws {
        let line = String(repeating: "abcdefghij", count: 5)
        write(line)
        try drag(from: (0, 0), to: (1, 9))
        #expect(engine.selectedText == line)
    }

    @Test func aSecondPressSelectsTheWordAndAThirdTheLine() throws {
        write("one two three")
        try click(row: 0, column: 5, time: 100)
        try click(row: 0, column: 5, time: 100.1)
        #expect(engine.selectedText == "two")
        try click(row: 0, column: 5, time: 100.2)
        #expect(engine.selectedText == "one two three")
    }

    @Test func shiftSelectsWhileTheProgramHasTheMouse() throws {
        write(Self.wantsMouse + "some text")
        try drag(from: (0, 0), to: (0, 3), flags: .shift)
        #expect(engine.selectedText == "some")
        #expect(host.sent.isEmpty)
    }

    @Test func theSelectionStaysOnItsTextAndEndsWithTyping() throws {
        write("some text\r\n")
        try drag(from: (0, 0), to: (0, 3))
        write((1...20).map { "line \($0)\r\n" }.joined())
        #expect(engine.selectedText == "some")
        let copy = NSMenuItem(title: "Copy", action: #selector(TerminalView.copy(_:)), keyEquivalent: "c")
        #expect(view.validateMenuItem(copy))
        let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                                characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 0x24))
        view.key(key) {}
        #expect(!engine.hasSelection && !view.validateMenuItem(copy))
        #expect(host.sent == "\r")
    }
}
