import Foundation
import Testing
@testable import TerminalKit

@MainActor
struct CaptureTests {
    @Test func capturesEverythingTheProgramPrinted() throws {
        let t = try TerminalEngine(columns: 40, rows: 4)
        t.write(Data("one \u{1b}[31mred\u{1b}[0m\r\ntwo\r\n".utf8))
        var out = t.captureOutput()
        #expect(out.plainText == "one red\ntwo")
        #expect(out.runs.contains { $0.text == "red" && $0.style.fg == .palette(1) })
        // More lines than the screen has rows: the ones that scrolled away are still there.
        t.write(Data((3...9).map { "line \($0)\r\n" }.joined().utf8))
        out = t.captureOutput()
        #expect(out.plainText.hasPrefix("one red\ntwo\nline 3\n") && out.plainText.hasSuffix("line 9"))
        // A long line that wrapped comes back as one line.
        let wide = try TerminalEngine(columns: 10, rows: 4)
        wide.write(Data("abcdefghijklmnopqrstuvwxyz\r\nend".utf8))
        #expect(wide.captureOutput().plainText == "abcdefghijklmnopqrstuvwxyz\nend")
    }

    @Test func keepsLongOutputAndCutsItByLines() throws {
        let t = try TerminalEngine(columns: 20, rows: 5)
        t.write(Data((1...5000).map { "\u{1b}[3\($0 % 7)m\($0)\u{1b}[0m\r\n" }.joined().utf8))
        let out = t.captureOutput()
        #expect(out.lineCount == 5000)
        #expect(out.plainText.hasPrefix("1\n2\n") && out.plainText.hasSuffix("4999\n5000"))
        let tail = out.lastLines(3)
        #expect(tail.plainText == "4998\n4999\n5000")
        #expect(tail.runs.first?.style.fg == .palette(UInt8(4998 % 7)))
        #expect(out.lastLines(9999) == out)
        #expect(StyledText().lineCount == 0)
        // With a small limit, the oldest lines go and the newest stay.
        let small = try TerminalEngine(columns: 20, rows: 5, scrollbackLines: 100)
        small.write(Data((1...20000).map { "\($0)\r\n" }.joined().utf8))
        let kept = small.captureOutput()
        #expect(kept.lineCount < 5000 && kept.plainText.hasSuffix("20000"))
    }

    @Test func parsesSGR() {
        let s = StyledText.parse(vt: "a\u{1b}[1;38;2;1;2;3mb\u{1b}[0mc\r\n")
        #expect(s.plainText == "abc")
        #expect(s.runs[1].style.bold && s.runs[1].style.fg == .rgb(1, 2, 3))
    }
}

@MainActor
struct ColumnTests {
    @Test func keepsGapsBetweenColumns() throws {
        let t = try TerminalEngine(columns: 40, rows: 10)
        t.write(Data("bin\todin\r\ngo\u{1b}[20Gtools\r\n".utf8))
        let out = t.captureOutput()
        #expect(out.plainText == "bin     odin\ngo                 tools")
    }
}
