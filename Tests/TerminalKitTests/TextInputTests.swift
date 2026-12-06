import AppKit
import Foundation
import Testing
@testable import TerminalKit

// The key tests here (and in TerminalEngineTests) assume the machine's keyboard layout is
// QWERTY or QWERTZ: `encode` asks the event what its key types with other modifiers
// (`characters(byApplyingModifiers:)`), and a made-up event answers from the current layout.

/// Stands in for the pane: keeps what the view sends to the program.
@MainActor
private final class Host: TerminalViewDelegate {
    var sent = Data()
    func terminalView(_ view: TerminalView, send data: Data) { sent.append(data) }
    func terminalView(_ view: TerminalView, paste text: String) {}
    func terminalView(_ view: TerminalView, didResizeTo columns: Int, rows: Int, cellWidth: Int, cellHeight: Int) {}
    func terminalViewFocusChanged(_ view: TerminalView, focused: Bool) {}

    /// What `action` made the view send.
    func sending(_ action: () -> Void) -> Data {
        sent = Data()
        action()
        return sent
    }
}

private func key(_ characters: String, plain: String? = nil, code: UInt16, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
    try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                                  context: nil, characters: characters, charactersIgnoringModifiers: plain ?? characters,
                                  isARepeat: false, keyCode: code))
}

private let nowhere = NSRange(location: NSNotFound, length: 0)

/// The view as the system's text input drives it. There is no window and no keyboard here:
/// keys are made-up events, and what an input method would do is called directly.
@MainActor
struct TextInputTests {
    private let view = TerminalView()
    private let engine: TerminalEngine
    private let host = Host()

    init() throws {
        engine = try TerminalEngine(columns: 20, rows: 4)
        view.engine = engine
        view.terminalDelegate = host
    }

    @Test func keysSendWhatTheyDidBeforeTextInput() throws {
        let keys = [
            try key("a", code: 0x00),
            try key("A", plain: "a", code: 0x00, flags: .shift),
            try key(" ", code: 0x31),
            try key("\r", code: 0x24),
            try key("\u{7f}", code: 0x33),
            try key("\t", code: 0x30),
            try key("\u{1b}", code: 0x35),
            try key("\u{F700}", code: 0x7E, flags: [.numericPad, .function]),
            try key("\u{F702}", code: 0x7B, flags: [.numericPad, .function]),
            try key("\u{F704}", code: 0x7A, flags: .function),
            try key("\u{F72C}", code: 0x74, flags: .function),
            try key("\u{F728}", code: 0x75, flags: .function),
            try key("\u{03}", code: 0x4C, flags: .numericPad),
            try key("\u{03}", plain: "c", code: 0x08, flags: .control),
            try key("\u{01}", plain: "a", code: 0x00, flags: .control),
            try key("\u{F702}", code: 0x7B, flags: [.numericPad, .function, .shift]),
        ]
        // In each of the modes a program can ask for, the key encodes as it does on its own.
        for mode in ["", "\u{1b}[?1h", "\u{1b}[>4;2m", "\u{1b}[>1u", "\u{1b}[>31u"] {
            engine.write(Data(mode.utf8))
            for event in keys {
                let expected = engine.encode(event) ?? Data()
                #expect(host.sending { view.keyDown(with: event) } == expected,
                        "key \(event.keyCode) with \(event.modifierFlags.rawValue) after \(mode.debugDescription)")
            }
        }
    }

    @Test func keysTheInputSystemSaysNothingAboutAreSent() throws {
        // For these AppKit names neither text nor a command. They are keys all the same.
        let keys = [
            try key("/", code: 0x2C, flags: .control),
            try key("/", code: 0x4B, flags: [.control, .numericPad]),
            try key("\u{01}", plain: "a", code: 0x00, flags: [.command, .control]),
            try key("\u{F702}", code: 0x7B, flags: [.command, .control, .numericPad, .function]),
        ]
        for mode in ["", "\u{1b}[>1u"] {
            engine.write(Data(mode.utf8))
            for event in keys {
                let expected = try #require(engine.encode(event), "key \(event.keyCode) after \(mode.debugDescription)")
                #expect(host.sending { view.keyDown(with: event) } == expected,
                        "key \(event.keyCode) with \(event.modifierFlags.rawValue) after \(mode.debugDescription)")
            }
        }
        engine.write(Data("\u{1b}[<u".utf8))
        #expect(host.sending { view.keyDown(with: keys[0]) } == Data([0x1F]))
        #expect(host.sending { view.keyDown(with: keys[1]) } == Data([0x2F]))
    }

    @Test func keysSendTheBytesAProgramExpects() throws {
        #expect(host.sending { view.keyDown(with: try! key("a", code: 0x00)) } == Data("a".utf8))
        #expect(host.sending { view.keyDown(with: try! key("A", plain: "a", code: 0x00, flags: .shift)) } == Data("A".utf8))
        #expect(host.sending { view.keyDown(with: try! key("\r", code: 0x24)) } == Data([0x0D]))
        #expect(host.sending { view.keyDown(with: try! key("\u{7f}", code: 0x33)) } == Data([0x7F]))
        #expect(host.sending { view.keyDown(with: try! key("\u{1b}", code: 0x35)) } == Data([0x1B]))
        #expect(host.sending { view.keyDown(with: try! key("\u{03}", plain: "c", code: 0x08, flags: .control)) } == Data([0x03]))
        #expect(host.sending { view.keyDown(with: try! key("\u{F702}", code: 0x7B, flags: [.numericPad, .function])) } == Data("\u{1b}[D".utf8))
        #expect(host.sending { view.keyDown(with: try! key("\u{F704}", code: 0x7A, flags: .function)) } == Data("\u{1b}OP".utf8))
    }

    @Test func aCompositionSendsNothingUntilItEnds() throws {
        // A dead key: the accent waits for its letter.
        #expect(host.sending { view.setMarkedText("´", selectedRange: NSRange(location: 1, length: 0), replacementRange: nowhere) }.isEmpty)
        #expect(view.hasMarkedText())
        #expect(view.markedRange() == NSRange(location: 0, length: 1))
        #expect(view.selectedRange() == NSRange(location: 1, length: 0))
        #expect(view.attributedSubstring(forProposedRange: NSRange(location: 0, length: 5), actualRange: nil)?.string == "´")
        // The letter: the two come as one character.
        #expect(host.sending { view.insertText("á", replacementRange: nowhere) } == Data("á".utf8))
        #expect(!view.hasMarkedText())
        #expect(view.markedRange() == nowhere)
        #expect(view.selectedRange() == nowhere)
        #expect(view.attributedSubstring(forProposedRange: NSRange(location: 0, length: 5), actualRange: nil) == nil)
    }

    @Test func anInputMethodComposesInSteps() throws {
        // Syllables come and go, as attributed strings; then the chosen characters arrive.
        let sent = host.sending {
            view.setMarkedText(NSAttributedString(string: "に"), selectedRange: NSRange(location: 1, length: 0), replacementRange: nowhere)
            view.setMarkedText(NSAttributedString(string: "にほ"), selectedRange: NSRange(location: 2, length: 0), replacementRange: nowhere)
            view.setMarkedText(NSAttributedString(string: "日本"), selectedRange: NSRange(location: 0, length: 2), replacementRange: nowhere)
        }
        #expect(sent.isEmpty)
        #expect(view.markedRange() == NSRange(location: 0, length: 2))
        #expect(view.selectedRange() == NSRange(location: 0, length: 2))
        var actual = NSRange()
        #expect(view.attributedSubstring(forProposedRange: NSRange(location: 1, length: 9), actualRange: &actual)?.string == "本")
        #expect(actual == NSRange(location: 1, length: 1))
        #expect(host.sending { view.insertText(NSAttributedString(string: "日本"), replacementRange: nowhere) } == Data("日本".utf8))
        #expect(!view.hasMarkedText())
        // Deleting the last syllable ends the composition with nothing typed.
        view.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0), replacementRange: nowhere)
        #expect(host.sending { view.setMarkedText("", selectedRange: NSRange(location: 0, length: 0), replacementRange: nowhere) }.isEmpty)
        #expect(!view.hasMarkedText())
        // A selection the input system gives beyond the text is brought inside it.
        view.setMarkedText("ab", selectedRange: NSRange(location: NSNotFound, length: 0), replacementRange: nowhere)
        #expect(view.selectedRange() == NSRange(location: 2, length: 0))
        view.setMarkedText("ab", selectedRange: NSRange(location: 1, length: 7), replacementRange: nowhere)
        #expect(view.selectedRange() == NSRange(location: 1, length: 1))
    }

    @Test func textNoKeyTypedIsSentAsTyped() throws {
        // The emoji picker, dictation.
        #expect(host.sending { view.insertText("👍🏽", replacementRange: nowhere) } == Data("👍🏽".utf8))
        // It is typed text, not a paste: no bracketed-paste wrapping.
        engine.write(Data("\u{1b}[?2004h".utf8))
        #expect(host.sending { view.insertText("déjà vu", replacementRange: nowhere) } == Data("déjà vu".utf8))
        #expect(host.sending { view.insertText("", replacementRange: nowhere) }.isEmpty)
    }

    @Test func endingACompositionTypesWhatWasMarked() throws {
        view.setMarkedText("ˇ", selectedRange: NSRange(location: 1, length: 0), replacementRange: nowhere)
        #expect(host.sending { view.unmarkText() } == Data("ˇ".utf8))
        #expect(!view.hasMarkedText())
        #expect(host.sending { view.unmarkText() }.isEmpty)
    }

    @Test func aCompositionIsDroppedWithTheKeyboard() throws {
        view.setMarkedText("´", selectedRange: NSRange(location: 1, length: 0), replacementRange: nowhere)
        #expect(host.sending { _ = view.resignFirstResponder() }.isEmpty)
        #expect(!view.hasMarkedText())
        // And with the program it was for.
        view.setMarkedText("´", selectedRange: NSRange(location: 1, length: 0), replacementRange: nowhere)
        #expect(host.sending { view.engine = nil }.isEmpty)
        #expect(!view.hasMarkedText())
    }

    @Test func aCommandOnlyCountsForTheKeyBeingHandled() throws {
        // Return: the input system names a command, and the key itself is sent.
        #expect(host.sending { view.keyDown(with: try! key("\r", code: 0x24)) } == Data([0x0D]))
        // The same command with no key behind it does nothing (and doesn't beep).
        #expect(host.sending { view.doCommand(by: #selector(NSResponder.insertNewline(_:))) }.isEmpty)
        #expect(host.sending { view.doCommand(by: #selector(NSResponder.cancelOperation(_:))) }.isEmpty)
    }

    /// Keys pressed while text is marked. Where a real input method would answer the key,
    /// `key(_:interpretedBy:)` is given what it would do.
    @Test func aKeyOfACompositionSendsWhatItCommitsAsText() throws {
        let atEnd = NSRange(location: 1, length: 0)
        let backspace = try key("\u{7f}", code: 0x33), escape = try key("\u{1b}", code: 0x35)

        // An input method's ⌃J commits what was composed: the text, not a line feed.
        let controlJ = try key("\n", plain: "j", code: 0x26, flags: .control)
        view.setMarkedText("にほん", selectedRange: NSRange(location: 3, length: 0), replacementRange: nowhere)
        #expect(host.sending { view.key(controlJ) { view.insertText("日本", replacementRange: nowhere) } } == Data("日本".utf8))

        // From here every key is reported as an escape sequence (the Kitty protocol, all
        // of it), so text sent as text can't be mistaken for a key carrying it.
        engine.write(Data("\u{1b}[>31u".utf8))
        let a = try key("a", code: 0x00)
        #expect(engine.encode(a)?.first == 0x1B)

        // A key ends the composition by typing. (Here AppKit does it, with no keyboard
        // layout to join the two: it ends the composition as it stands, then inserts the letter.)
        view.setMarkedText("´", selectedRange: atEnd, replacementRange: nowhere)
        #expect(host.sending { view.keyDown(with: a) } == Data("´a".utf8))
        #expect(!view.hasMarkedText())

        // ⌃M commits: the text isn't sent as ⌃M's.
        let controlM = try key("\r", plain: "m", code: 0x2E, flags: .control)
        view.setMarkedText("にほん", selectedRange: NSRange(location: 3, length: 0), replacementRange: nowhere)
        #expect(host.sending { view.key(controlM) { view.insertText("日本", replacementRange: nowhere) } } == Data("日本".utf8))

        // A key that commits and is passed on as a command (an arrow after a Korean
        // syllable): the text, then the key.
        let right = try key("\u{F703}", code: 0x7C, flags: [.numericPad, .function])
        view.setMarkedText("한", selectedRange: atEnd, replacementRange: nowhere)
        let sent = host.sending {
            view.key(right) {
                view.insertText("한", replacementRange: nowhere)
                view.doCommand(by: #selector(NSResponder.moveRight(_:)))
            }
        }
        #expect(sent == Data("한".utf8) + (try #require(engine.encode(right))))

        // Escape commits a syllable and isn't passed on: the text alone.
        view.setMarkedText("한", selectedRange: atEnd, replacementRange: nowhere)
        #expect(host.sending { view.key(escape) { view.insertText("한", replacementRange: nowhere) } } == Data("한".utf8))

        // Backspace and Escape on a pending accent are the composition's, not the
        // program's. (Here AppKit names their commands and leaves the accent marked.)
        view.setMarkedText("´", selectedRange: atEnd, replacementRange: nowhere)
        #expect(host.sending { view.keyDown(with: backspace) }.isEmpty)
        #expect(host.sending { view.keyDown(with: escape) }.isEmpty)
        #expect(view.hasMarkedText())
        // An input system takes the accent away for them.
        #expect(host.sending { view.key(backspace) { view.setMarkedText("", selectedRange: NSRange(), replacementRange: nowhere) } }.isEmpty)
        #expect(!view.hasMarkedText())
        // With nothing marked, the keys are keys again.
        #expect(host.sending { view.keyDown(with: backspace) } == engine.encode(backspace))
        #expect(host.sending { view.keyDown(with: escape) } == engine.encode(escape))

        // ⌃H an input method used up, handed back as a control character: not text.
        let controlH = try key("\u{08}", plain: "h", code: 0x04, flags: .control)
        view.setMarkedText("にほ", selectedRange: NSRange(location: 2, length: 0), replacementRange: nowhere)
        #expect(host.sending { view.key(controlH) { view.insertText("\u{08}", replacementRange: nowhere) } }.isEmpty)

        // The key that begins a composition sends nothing either.
        let accent = try key("", plain: "=", code: 0x18)
        #expect(host.sending { view.key(accent) { view.setMarkedText("´", selectedRange: atEnd, replacementRange: nowhere) } }.isEmpty)
        #expect(view.hasMarkedText())
    }

    @Test func halvesOfACharacterAreJoined() throws {
        // Unicode Hex Input inserts 😀 as two UTF-16 units, one at a time.
        var units: [unichar] = [0xD83D, 0xDE00]
        let first = NSString(characters: &units, length: 1), second = NSString(characters: &units[1], length: 1)
        #expect(host.sending { view.insertText(first, replacementRange: nowhere) }.isEmpty)
        #expect(host.sending { view.insertText(second, replacementRange: nowhere) } == Data("😀".utf8))
        // A second half with no first is nothing, and other text in between forgets the first.
        #expect(host.sending { view.insertText(second, replacementRange: nowhere) }.isEmpty)
        #expect(host.sending { view.insertText(first, replacementRange: nowhere) }.isEmpty)
        #expect(host.sending { view.insertText("a", replacementRange: nowhere) } == Data("a".utf8))
        #expect(host.sending { view.insertText(second, replacementRange: nowhere) }.isEmpty)
        // Typed by keys: the key of the first half sends nothing, not even itself.
        let digit = try key("4", code: 0x15)
        #expect(host.sending { view.key(digit) { view.insertText(first, replacementRange: nowhere) } }.isEmpty)
        #expect(host.sending { view.key(digit) { view.insertText(second, replacementRange: nowhere) } } == Data("😀".utf8))
    }

    @Test func optionAsMetaNeverComposes() throws {
        let before = TerminalEngine.optionComposes
        defer { TerminalEngine.optionComposes = before }
        let optionB = try key("∫", plain: "b", code: 0x0B, flags: .option)

        TerminalEngine.optionComposes = false
        #expect(engine.encode(optionB) == Data("\u{1b}b".utf8))
        #expect(host.sending { view.keyDown(with: optionB) } == Data("\u{1b}b".utf8))
        // Also with a composition under way: the key is Meta, and the composition goes on.
        view.setMarkedText("´", selectedRange: NSRange(location: 1, length: 0), replacementRange: nowhere)
        #expect(host.sending { view.keyDown(with: optionB) } == Data("\u{1b}b".utf8))
        #expect(view.hasMarkedText())
        #expect(host.sending { view.insertText("é", replacementRange: nowhere) } == Data("é".utf8))

        // Option composes: the character Option makes is what the program gets.
        TerminalEngine.optionComposes = true
        #expect(host.sending { view.keyDown(with: optionB) } == Data("∫".utf8))
    }

    @Test func theEngineEncodesWhatTheInputSystemMadeOfAKey() throws {
        let a = try key("a", code: 0x00)
        #expect(engine.encode(a, text: "á") == Data("á".utf8))
        #expect(engine.encode(a, text: "a") == engine.encode(a))
        #expect(engine.encode(a, composing: true) == nil)
        #expect(engine.encode(text: "日本") == Data("日本".utf8))
        #expect(engine.encode(text: "") == nil)
        // An input method confirms with Return: its text is sent, not the Return.
        let enter = try key("\r", code: 0x24)
        #expect(engine.encode(enter, text: "日本") == Data("日本".utf8))
        // A control character isn't text: the key and its modifiers say what to send.
        #expect(engine.encode(enter, text: "\r") == Data([0x0D]))
        let controlC = try key("\u{03}", plain: "c", code: 0x08, flags: .control)
        #expect(engine.encode(controlC, text: "\u{03}") == Data([0x03]))
        // With the Kitty keyboard protocol a composing key is still not reported, and text is text.
        engine.write(Data("\u{1b}[>1u".utf8))
        #expect(engine.encode(a, composing: true) == nil)
        #expect(engine.encode(a, text: "á") == Data("á".utf8))
        #expect(engine.encode(controlC) == Data("\u{1b}[99;5u".utf8))
        // Text no key typed stays plain text, also with all of the protocol on.
        engine.write(Data("\u{1b}[>31u".utf8))
        #expect(engine.encode(a)?.first == 0x1B)
        #expect(engine.encode(text: "日本") == Data("日本".utf8))
        #expect(engine.encode(text: "a") == Data("a".utf8))
    }

    @Test func typingJumpsToTheNewestOutput() throws {
        engine.write(Data((1...40).map { "line \($0)\r\n" }.joined().utf8))
        engine.scroll(toRow: 0)
        #expect(!engine.scrollbar.isAtBottom)
        view.keyDown(with: try key("a", code: 0x00))
        #expect(engine.scrollbar.isAtBottom)
        engine.scroll(toRow: 0)
        view.insertText("👍", replacementRange: nowhere)
        #expect(engine.scrollbar.isAtBottom)
    }

    @Test func theInputSystemIsToldWhereTheCursorIs() throws {
        view.contentInsets = NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 14)
        let cell = view.cellSize
        engine.write(Data("one\r\nab".utf8))
        // Nothing marked: the cursor's cell, whatever range is asked for.
        #expect(view.textInputRect(for: nowhere) == NSRect(x: 14 + 2 * cell.width, y: 10 + cell.height, width: cell.width, height: cell.height))
        #expect(view.firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil).size == cell)
        // Marked text: the cells of the part asked for (日 and 本 take two each).
        view.setMarkedText("a日本", selectedRange: NSRange(location: 3, length: 0), replacementRange: nowhere)
        #expect(view.textInputRect(for: NSRange(location: 0, length: 3)) == NSRect(x: 14 + 2 * cell.width, y: 10 + cell.height, width: 5 * cell.width, height: cell.height))
        #expect(view.textInputRect(for: NSRange(location: 1, length: 1)) == NSRect(x: 14 + 3 * cell.width, y: 10 + cell.height, width: 2 * cell.width, height: cell.height))
        // An empty range: the place where it starts.
        #expect(view.textInputRect(for: NSRange(location: 3, length: 0)) == NSRect(x: 14 + 7 * cell.width, y: 10 + cell.height, width: 0, height: cell.height))
        var actual = NSRange()
        #expect(view.firstRect(forCharacterRange: NSRange(location: 1, length: 9), actualRange: &actual).size == CGSize(width: 4 * cell.width, height: cell.height))
        #expect(actual == NSRange(location: 1, length: 2))
        #expect(view.validAttributesForMarkedText().isEmpty)
        // No window, no screen: no point on it is in the text.
        #expect(view.characterIndex(for: .zero) == NSNotFound)
    }
}

@MainActor
struct MarkedTextTests {
    private func frame(_ output: String, columns: Int = 10) throws -> TerminalFrame {
        let engine = try TerminalEngine(columns: columns, rows: 3)
        engine.write(Data(output.utf8))
        return try #require(engine.frame(force: true))
    }

    private func line(_ frame: TerminalFrame, row: Int = 0) -> String {
        frame.cells[row - frame.firstRow].map { $0.text.isEmpty ? " " : $0.text }.joined()
    }

    @Test func splitsAndMeasuresLikeTheTerminal() {
        let glyphs = MarkedText(text: "a日e\u{301}👍🏽").glyphs
        #expect(glyphs.map(\.text) == ["a", "日", "e\u{301}", "👍🏽"])
        #expect(glyphs.map(\.columns) == [1, 2, 1, 2])
        #expect(glyphs.map(\.utf16) == [0..<1, 1..<2, 2..<4, 4..<8])
        // A mark on its own still takes a cell, so a pending accent can be seen.
        #expect(MarkedText(text: "\u{301}").glyphs.map(\.columns) == [1])
        #expect(MarkedText().glyphs.isEmpty)
    }

    @Test func isDrawnAtTheCursor() throws {
        let frame = try frame("ab")
        #expect(frame.layout(of: MarkedText()) == nil)
        let layout = try #require(frame.layout(of: MarkedText(text: "´", selection: NSRange(location: 1, length: 0))))
        #expect(layout.row == 0 && layout.glyphs.map(\.column) == [2] && layout.caretColumn == 3)
        let shown = frame.showing(layout)
        #expect(line(shown) == "ab´       ")
        #expect(shown.cells[0 - shown.firstRow][2].underline == 1)
        #expect(shown.cells[0 - shown.firstRow][1].underline == 0)
        #expect(shown.cursor.x == 3 && shown.cursor.y == 0)
        // The engine's own cells are untouched: the text isn't the program's yet.
        #expect(line(frame) == "ab        ")
    }

    @Test func wideCharactersTakeTwoCells() throws {
        let frame = try frame("ab")
        let layout = try #require(frame.layout(of: MarkedText(text: "日本", selection: NSRange(location: 1, length: 0))))
        #expect(layout.glyphs.map(\.column) == [2, 4])
        // The caret is after the selected part.
        #expect(layout.caretColumn == 4)
        #expect(layout.columns(for: NSRange(location: 0, length: 2)) == 2..<6)
        #expect(layout.columns(for: NSRange(location: 1, length: 1)) == 4..<6)
        #expect(layout.columns(for: NSRange(location: 2, length: 0)) == 6..<6)
        #expect(layout.utf16Index(atColumn: 2) == 0 && layout.utf16Index(atColumn: 3) == 0)
        #expect(layout.utf16Index(atColumn: 5) == 1 && layout.utf16Index(atColumn: 6) == nil)
        let shown = frame.showing(layout)
        let row = shown.cells[0 - shown.firstRow]
        #expect(row[2].text == "日" && row[2].wide && row[3].isBlank && row[4].text == "本" && row[4].wide)
        #expect(shown.cursor.x == 4)
    }

    @Test func staysInsideTheRow() throws {
        // At the right edge the text moves left to fit.
        let frame = try frame("abcdefgh")
        let layout = try #require(frame.layout(of: MarkedText(text: "xyz!", selection: NSRange(location: 4, length: 0))))
        #expect(layout.glyphs.map(\.column) == [6, 7, 8, 9])
        let shown = frame.showing(layout)
        #expect(line(shown) == "abcdefxyz!")
        #expect(shown.cursor.x == 9)
        // Longer than the row: its end, where the caret is, stays in sight.
        let long = try #require(frame.layout(of: MarkedText(text: "0123456789ABC", selection: NSRange(location: 13, length: 0))))
        #expect(long.glyphs.first?.column == -3)
        #expect(line(frame.showing(long)) == "3456789ABC")
        #expect(frame.showing(long).cursor.x == 9)
        // With the caret further back, the text moves right until the caret is in the row.
        let middle = try #require(frame.layout(of: MarkedText(text: "0123456789ABC", selection: NSRange(location: 2, length: 0))))
        #expect(line(frame.showing(middle)) == "23456789AB")
        #expect(frame.showing(middle).cursor.x == 0)
        let start = try #require(frame.layout(of: MarkedText(text: "0123456789ABC", selection: NSRange(location: 0, length: 0))))
        #expect(line(frame.showing(start)) == "0123456789")
        #expect(frame.showing(start).cursor.x == 0)
    }

    @Test func cutsNoWideCharacterInHalf() throws {
        // The cursor is moved onto the second cell of 日: text marked there replaces all of it.
        let frame = try frame("a日b\u{1b}[1;3H")
        #expect(frame.cursor.x == 2)
        let layout = try #require(frame.layout(of: MarkedText(text: "x", selection: NSRange(location: 1, length: 0))))
        let shown = frame.showing(layout)
        #expect(line(shown) == "a xb      ")
        #expect(!shown.cells[0 - shown.firstRow][1].wide)
    }

    @Test func needsTheCursorInTheViewport() throws {
        let engine = try TerminalEngine(columns: 10, rows: 3)
        engine.write(Data((1...30).map { "\($0)\r\n" }.joined().utf8))
        engine.scroll(toRow: 0)
        let frame = try #require(engine.frame(force: true))
        #expect(!frame.cursor.isInViewport)
        #expect(frame.layout(of: MarkedText(text: "´")) == nil)
    }
}

/// How many rows a live block shows: those the program has written to.
@MainActor @Suite struct WrittenRowsTests {
    private func rows(after text: String) throws -> Int? {
        let engine = try TerminalEngine(columns: 20, rows: 10)
        engine.write(Data(text.utf8))
        return engine.writtenRows
    }

    @Test func theRowsDownToTheCursor() throws {
        #expect(try rows(after: "") == 1)
        #expect(try rows(after: "one") == 1)
        // The cursor waits at the start of the next row: that row isn't counted yet.
        #expect(try rows(after: "one\r\ntwo\r\n") == 2)
        #expect(try rows(after: "one\r\ntwo\r\nthr") == 3)
    }

    @Test func aProgramThatGoesBackUpKeepsWhatItPrintedBelow() throws {
        // Progress of several lines: four printed, then up three to write the first again.
        #expect(try rows(after: "a\r\nb\r\nc\r\nd\u{1b}[3A\rA") == 4)
        // Up from the blank row after the last line, too.
        #expect(try rows(after: "a\r\nb\r\nc\r\n\u{1b}[3A") == 3)
    }

    @Test func whatWasErasedIsNotCounted() throws {
        #expect(try rows(after: "a\r\nb\r\nc\r\nd\u{1b}[3A\u{1b}[J") == 1)
        #expect(try rows(after: "a\r\nb\r\nc\u{1b}[2J\u{1b}[H") == 1)
    }
}
