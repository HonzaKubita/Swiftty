import Foundation
import Testing
@testable import TerminalKit

/// What a terminal of `columns` holds after a program printed `output`, as styled text.
@MainActor
private func capture(_ output: String, columns: Int = 40, rows: Int = 4) throws -> StyledText {
    let t = try TerminalEngine(columns: columns, rows: rows)
    t.write(Data(output.utf8))
    return t.captureOutput()
}

private func run(_ text: String, _ change: (inout TermStyle) -> Void = { _ in }) -> StyledText.Run {
    var style = TermStyle()
    change(&style)
    return StyledText.Run(text: text, style: style)
}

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

    @Test func plainTextIsOneRun() throws {
        #expect(try capture("").runs == [])
        #expect(try capture("hello").runs == [run("hello")])
        #expect(try capture("hello\r\nworld\r\n").runs == [run("hello\nworld")])
        // A line feed alone keeps the column.
        #expect(try capture("ab\ncd").runs == [run("ab\n  cd")])
    }

    @Test func keepsColors() throws {
        let out = try capture("\u{1b}[31mred\u{1b}[92mbright\u{1b}[38;5;200mindexed\u{1b}[38;2;1;2;3mdirect\u{1b}[0m plain")
        #expect(out.runs == [
            run("red") { $0.fg = .palette(1) },
            run("bright") { $0.fg = .palette(10) },
            run("indexed") { $0.fg = .palette(200) },
            run("direct") { $0.fg = .rgb(1, 2, 3) },
            run(" plain"),
        ])
        let back = try capture("\u{1b}[44mblue\u{1b}[103mbright\u{1b}[48;5;17mindexed\u{1b}[48;2;4;5;6mdirect\u{1b}[49m.\u{1b}[33;45mboth")
        #expect(back.runs == [
            run("blue") { $0.bg = .palette(4) },
            run("bright") { $0.bg = .palette(11) },
            run("indexed") { $0.bg = .palette(17) },
            run("direct") { $0.bg = .rgb(4, 5, 6) },
            run("."),
            run("both") { $0.fg = .palette(3); $0.bg = .palette(5) },
        ])
        // The default colors, asked for by name, are no color.
        #expect(try capture("\u{1b}[31;41mx\u{1b}[39;49my").runs == [run("x") { $0.fg = .palette(1); $0.bg = .palette(1) }, run("y")])
    }

    @Test func keepsAttributes() throws {
        let out = try capture("\u{1b}[1mbold\u{1b}[0m \u{1b}[3mitalic\u{1b}[0m \u{1b}[4munder\u{1b}[0m \u{1b}[7minverse\u{1b}[0m "
            + "\u{1b}[2mfaint\u{1b}[0m \u{1b}[9mstruck\u{1b}[0m \u{1b}[8mhidden\u{1b}[0m", columns: 80)
        #expect(out.runs == [
            run("bold") { $0.bold = true }, run(" "),
            run("italic") { $0.italic = true }, run(" "),
            run("under") { $0.underline = true }, run(" "),
            run("inverse") { $0.inverse = true }, run(" "),
            run("faint") { $0.faint = true }, run(" "),
            run("struck") { $0.strikethrough = true }, run(" "),
            run("hidden") { $0.invisible = true },
        ])
        // Together, and taken away one by one.
        let mixed = try capture("\u{1b}[1;3;4;31mall\u{1b}[22mnot bold\u{1b}[23mnot italic\u{1b}[24mnot under\u{1b}[39mplain", columns: 80)
        #expect(mixed.runs == [
            run("all") { $0.bold = true; $0.italic = true; $0.underline = true; $0.fg = .palette(1) },
            run("not bold") { $0.italic = true; $0.underline = true; $0.fg = .palette(1) },
            run("not italic") { $0.underline = true; $0.fg = .palette(1) },
            run("not under") { $0.fg = .palette(1) },
            run("plain"),
        ])
        // Every kind of underline is an underline; its color isn't kept.
        let lines = try capture("\u{1b}[4:2mdouble\u{1b}[4:3mcurly\u{1b}[4:4mdotted\u{1b}[4:5mdashed\u{1b}[58;5;9mcolored\u{1b}[58;2;1;2;3mdirect\u{1b}[0m", columns: 80)
        #expect(lines.runs == [run("doublecurlydotteddashedcoloreddirect") { $0.underline = true }])
        // What a block of text can't show (blinking, a line above) leaves the text plain.
        #expect(try capture("a\u{1b}[5mblink\u{1b}[25m\u{1b}[53mover\u{1b}[0mb").runs == [run("ablinkoverb")])
    }

    @Test func aLineBreakHasNoStyle() throws {
        // A color that runs over several lines colors the text, not the breaks between.
        let out = try capture("\u{1b}[31mone\r\ntwo\r\n\r\nthree\u{1b}[0m\r\n")
        #expect(out.runs == [
            run("one") { $0.fg = .palette(1) }, run("\n"),
            run("two") { $0.fg = .palette(1) }, run("\n\n"),
            run("three") { $0.fg = .palette(1) },
        ])
    }

    @Test func gapsAreSpacesWithNoStyle() throws {
        // Cells the program moved over without writing.
        #expect(try capture("a\u{1b}[10Gb").runs == [run("a        b")])
        #expect(try capture("\u{1b}[4;31ma\u{1b}[10Gb\u{1b}[0m").runs == [
            run("a") { $0.underline = true; $0.fg = .palette(1) },
            run("        "),
            run("b") { $0.underline = true; $0.fg = .palette(1) },
        ])
        #expect(try capture("\u{1b}[5Cindented").runs == [run("     indented")])
        #expect(try capture("\u{1b}[4ma\tb\u{1b}[0m").runs == [run("a") { $0.underline = true }, run("       "), run("b") { $0.underline = true }])
        // Spaces it wrote keep their style, also at the end of a line.
        #expect(try capture("\u{1b}[4mab  \u{1b}[0m\r\nx").runs == [run("ab  ") { $0.underline = true }, run("\nx")])
        #expect(try capture("\u{1b}[41m  \u{1b}[0mx").runs == [run("  ") { $0.bg = .palette(1) }, run("x")])
        #expect(try capture("a   \r\nb").runs == [run("a   \nb")])
    }

    @Test func erasedCellsAreSpacesWithNoStyle() throws {
        // Erasing with a background set leaves cells that carry only the background.
        #expect(try capture("ab\u{1b}[44m\u{1b}[K\u{1b}[0m\r\ncd", columns: 6).runs == [run("ab    \ncd")])
        #expect(try capture("\u{1b}[44m\u{1b}[2K\u{1b}[0m\r\ncd", columns: 6).runs == [run("      \ncd")])
        #expect(try capture("ab\u{1b}[44m\u{1b}[3X\u{1b}[0m\u{1b}[3Ccd", columns: 10).runs == [run("ab   cd")])
        // Erasing with no background leaves nothing.
        #expect(try capture("abcdef\u{1b}[3D\u{1b}[K\r\nx", columns: 10).runs == [run("abc\nx")])
        #expect(try capture("a\r\nabcdef\u{1b}[2K\r\nx", columns: 10).runs == [run("a\n\nx")])
        // Cells put in between with a background set are the same: spaces, no style.
        #expect(try capture("abc\u{1b}[1G\u{1b}[41m\u{1b}[2@\u{1b}[0m", columns: 10).runs == [run("  abc")])
        // Erasing in a row that wrapped ends the line there.
        #expect(try capture("abcdefghijkl\u{1b}[1;8H\u{1b}[41m\u{1b}[3X\u{1b}[0m", columns: 10).runs == [run("abcdefg   \nkl")])
    }

    @Test func trimsBlanksAroundTheOutput() throws {
        // Blank lines before the first text and after the last go; those between stay.
        #expect(try capture("\r\n\r\nfirst\r\n\r\n\r\nlast\r\n\r\n\r\n", rows: 12).runs == [run("first\n\n\nlast")])
        // So do spaces and breaks at the very end, whatever their style.
        #expect(try capture("end\u{1b}[4m   \u{1b}[0m\r\n").runs == [run("end")])
        #expect(try capture("\u{1b}[31mend\u{1b}[0m  \r\n \r\n").runs == [run("end") { $0.fg = .palette(1) }])
        // Spaces before the first text stay.
        #expect(try capture("  two").runs == [run("  two")])
        #expect(try capture("\u{1b}[3;5Hlow").runs == [run("    low")])
        #expect(try capture("a\u{a0}\r\n").runs == [run("a")])
        #expect(try capture("   \r\n").runs == [])
        #expect(try capture("   \r\n").isEmpty)
    }

    @Test func joinsLinesThatWrapped() throws {
        #expect(try capture("abcdefghijklmnopqrstuvwxyz\r\nend", columns: 10).runs == [run("abcdefghijklmnopqrstuvwxyz\nend")])
        // A line as long as the screen is wide isn't a wrapped one.
        #expect(try capture("abcdefghij\r\nklm", columns: 10).runs == [run("abcdefghij\nklm")])
        // A style goes on over the wrap, and one can start right at it.
        #expect(try capture("\u{1b}[31mabcdefghijklm\u{1b}[0mno", columns: 10).runs == [run("abcdefghijklm") { $0.fg = .palette(1) }, run("no")])
        #expect(try capture("abcdefghij\u{1b}[1mklm", columns: 10).runs == [run("abcdefghij"), run("klm") { $0.bold = true }])
        // Wrapping over more rows than the screen has.
        let long = String(repeating: "0123456789", count: 12)
        #expect(try capture(long + "\r\nend", columns: 10, rows: 3).runs == [run(long + "\nend")])
        // A gap in the row a line wrapped onto.
        #expect(try capture("abcdefghijk\u{1b}[5Gz", columns: 10).runs == [run("abcdefghijk   z")])
    }

    @Test func keepsWideCharactersAndClusters() throws {
        #expect(try capture("日本語 ok").runs == [run("日本語 ok")])
        #expect(try capture("\u{1b}[32m日本\u{1b}[0m語").runs == [run("日本") { $0.fg = .palette(2) }, run("語")])
        // Half of a wide character written over: the other half is a gap.
        #expect(try capture("日本\u{1b}[1;2Hx").runs == [run(" x本")])
        // A wide character that doesn't fit at the end of a row moves to the next: nothing is added.
        #expect(try capture("abcdefghi日本x", columns: 10).runs == [run("abcdefghi日本x")])
        // Characters made of several code points.
        #expect(try capture("cafe\u{301} nai\u{308}ve").runs == [run("cafe\u{301} nai\u{308}ve")])
        #expect(try capture("\u{1b}[?2027hup 👍🏽 family 👨‍👩‍👧 flag 🇨🇿 end").runs == [run("up 👍🏽 family 👨‍👩‍👧 flag 🇨🇿 end")])
        #expect(try capture("up 👍🏽 family 👨‍👩‍👧 flag 🇨🇿 end").plainText == "up 👍🏽 family 👨‍👩‍👧 flag 🇨🇿 end")
        #expect(try capture("\u{1b}[?2027h\u{1b}[1m👍🏽\u{1b}[0m!").runs == [run("👍🏽") { $0.bold = true }, run("!")])
    }

    @Test func keepsWhatScrolledAway() throws {
        // Styles, wrapped lines and blank lines from the scrollback, as from the screen.
        let lines = (1...200).map { n -> String in
            switch n % 4 {
            case 0: "\u{1b}[1;3\(n % 8)mline \(n)\u{1b}[0m"
            case 1: String(repeating: "\(n % 10)", count: 25)
            case 2: ""
            default: "plain \(n)\u{1b}[20G\u{1b}[4mx\u{1b}[0m"
            }
        }
        let out = try capture(lines.joined(separator: "\r\n"), columns: 20, rows: 5)
        var expected: [StyledText.Run] = []
        func add(_ text: String, _ change: (inout TermStyle) -> Void = { _ in }) {
            let next = run(text, change)
            if let last = expected.last, last.style == next.style { expected[expected.count - 1].text += text } else { expected.append(next) }
        }
        for n in 1...200 {
            if n > 1 { add("\n") }
            switch n % 4 {
            case 0: add("line \(n)") { $0.bold = true; $0.fg = .palette(UInt8(n % 8)) }
            case 1: add(String(repeating: "\(n % 10)", count: 25))
            case 2: break
            default:
                add("plain \(n)" + String(repeating: " ", count: 19 - "plain \(n)".count))
                add("x") { $0.underline = true }
            }
        }
        #expect(out.runs == expected)
        #expect(out.lineCount == 200)
    }

    @Test func leavesOutTheAlternateScreen() throws {
        let t = try TerminalEngine(columns: 20, rows: 4)
        t.write(Data("before\r\n\u{1b}[31mred\u{1b}[0m\r\n".utf8))
        // A full-screen program draws on the alternate screen and leaves it again.
        t.write(Data("\u{1b}[?1049h\u{1b}[2J\u{1b}[HFULL SCREEN\r\nmore".utf8))
        #expect(t.isAlternateScreen)
        t.write(Data("\u{1b}[?1049l".utf8))
        t.write(Data("after".utf8))
        #expect(t.captureOutput().runs == [run("before\n"), run("red") { $0.fg = .palette(1) }, run("\nafter")])
        // While it is up, it is what the terminal holds: the pane leaves it before capturing.
        t.write(Data("\u{1b}[?1049h\u{1b}[HFULL".utf8))
        #expect(t.captureOutput().runs == [run("FULL")])
    }

    @Test func followsAResize() throws {
        let t = try TerminalEngine(columns: 20, rows: 4)
        t.write(Data("\u{1b}[31mabcdefghijklmnopqr\u{1b}[0m\r\nshort\r\n".utf8))
        let expected = [run("abcdefghijklmnopqr") { $0.fg = .palette(1) }, run("\nshort")]
        #expect(t.captureOutput().runs == expected)
        // Narrower: the long line wraps, and still comes back as one.
        t.resize(columns: 7, rows: 4, cellWidth: 8, cellHeight: 16)
        #expect(t.captureOutput().runs == expected)
        t.resize(columns: 30, rows: 2, cellWidth: 8, cellHeight: 16)
        #expect(t.captureOutput().runs == expected)
    }

    @Test func keepsTheAddressBehindALink() throws {
        let address = URL(string: "https://example.com/a;b")
        // It isn't in the text, and a change of colors inside the link doesn't end it.
        let out = try capture("\u{1b}]8;id=1;https://example.com/a;b\u{1b}\\my \u{1b}[31mlink\u{1b}[0m\u{1b}]8;;\u{1b}\\ text")
        #expect(out.runs == [run("my ") { $0.link = address; $0.isLinked = true }, run("link") { $0.link = address; $0.isLinked = true; $0.fg = .palette(1) }, run(" text")])
        // One that isn't a web address isn't kept, only that there was one.
        #expect(try capture("\u{1b}]8;;file:///etc/passwd\u{1b}\\link\u{1b}]8;;\u{1b}\\ text").runs == [run("link") { $0.isLinked = true }, run(" text")])
    }

    @Test func leavesOutWhatIsNotText() throws {
        // A title, the bell.
        #expect(try capture("link \u{1b}]0;title\u{07}text\u{07}").runs == [run("link text")])
        // Text written over other text: what is on the screen counts.
        #expect(try capture("progress 10%\rprogress 99%\r\ndone").runs == [run("progress 99%\ndone")])
        #expect(try capture("abc\u{08}\u{08}X").runs == [run("aXc")])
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
