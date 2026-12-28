import Foundation
import GhosttyVt

/// A color as a terminal program asked for it, resolved against a theme when drawn.
public enum TermColor: Sendable, Hashable {
    case `default`
    case palette(UInt8)
    case rgb(UInt8, UInt8, UInt8)
}

/// Text attributes from SGR sequences.
public struct TermStyle: Sendable, Hashable {
    public var fg: TermColor = .default
    public var bg: TermColor = .default
    public var bold = false
    public var faint = false
    public var italic = false
    public var underline = false
    public var strikethrough = false
    public var inverse = false
    public var invisible = false
    /// The web address the program put behind the text (OSC 8).
    public var link: URL?
    /// The program linked the text, also when `link` is nil because it is to something a
    /// click may not open: an address written in the text is then not a link either.
    public var isLinked = false

    public init() {}
}

/// Terminal output as runs of styled text: what a finished command block shows.
public struct StyledText: Sendable, Hashable {
    public struct Run: Sendable, Hashable {
        public var text: String
        public var style: TermStyle
    }

    public var runs: [Run]

    public init(runs: [Run] = []) { self.runs = runs }

    public var plainText: String { runs.map(\.text).joined() }

    /// How many lines the text has.
    public var lineCount: Int {
        guard !runs.isEmpty else { return 0 }
        return runs.reduce(1) { $0 + $1.text.utf8.reduce(0) { $1 == 0x0A ? $0 + 1 : $0 } }
    }

    /// The last `count` lines, styles kept.
    public func lastLines(_ count: Int) -> StyledText {
        var kept: [Run] = []
        var newlines = 0
        for run in runs.reversed() {
            var cut: String.Index?
            var index = run.text.endIndex
            while index > run.text.startIndex {
                index = run.text.index(before: index)
                if run.text[index] == "\n" {
                    newlines += 1
                    if newlines == count { cut = run.text.index(after: index); break }
                }
            }
            if let cut {
                if cut < run.text.endIndex { kept.append(Run(text: String(run.text[cut...]), style: run.style)) }
                break
            }
            kept.append(run)
        }
        return StyledText(runs: kept.reversed())
    }
    public var isEmpty: Bool { runs.allSatisfy { $0.text.allSatisfy(\.isWhitespace) } }

    /// Parse VT output (text, newlines, SGR and links) into styled runs. Other
    /// control sequences are skipped.
    public static func parse(vt: String) -> StyledText {
        var runs: [Run] = []
        var style = TermStyle()
        var current = ""
        let scalars = Array(vt.unicodeScalars)
        var i = 0

        func flush() {
            guard !current.isEmpty else { return }
            if let last = runs.last, last.style == style {
                runs[runs.count - 1].text += current
            } else {
                runs.append(Run(text: current, style: style))
            }
            current = ""
        }

        while i < scalars.count {
            let c = scalars[i]
            if c == "\u{1b}", i + 1 < scalars.count {
                let next = scalars[i + 1]
                if next == "[" {
                    // CSI: parameters, then a final byte in 0x40...0x7E.
                    var j = i + 2
                    var params = ""
                    while j < scalars.count, !(0x40...0x7E).contains(scalars[j].value) {
                        params.unicodeScalars.append(scalars[j])
                        j += 1
                    }
                    if j < scalars.count, scalars[j] == "m" {
                        flush()
                        applySGR(params, to: &style)
                    } else if j < scalars.count, scalars[j] == "C" {
                        // Cursor forward over empty cells: those are gaps between columns.
                        let n = max(1, Int(params) ?? 1)
                        flush()
                        let saved = style
                        style = TermStyle()
                        current = String(repeating: " ", count: min(n, 4096))
                        flush()
                        style = saved
                    }
                    i = j + 1
                    continue
                } else if next == "]" || next == "P" || next == "_" || next == "^" {
                    // OSC / DCS / APC / PM: skip to BEL or ST.
                    // (Of these, only a link is kept: OSC 8 ; parameters ; address.)
                    var j = i + 2
                    var end = scalars.count
                    while j < scalars.count {
                        if scalars[j] == "\u{07}" { end = j; j += 1; break }
                        if scalars[j] == "\u{1b}", j + 1 < scalars.count, scalars[j + 1] == "\\" { end = j; j += 2; break }
                        j += 1
                    }
                    if next == "]", i + 3 < end, scalars[i + 2] == "8", scalars[i + 3] == ";" {
                        let body = scalars[(i + 4)..<end]
                        if let separator = body.firstIndex(of: ";") {
                            flush()
                            var address = String.UnicodeScalarView()
                            address.append(contentsOf: body[(separator + 1)...])
                            style.link = LinkFinder.url(behind: String(address))
                            style.isLinked = !address.isEmpty
                        }
                    }
                    i = j
                    continue
                } else {
                    i += 2
                    continue
                }
            }
            if c == "\r" { i += 1; continue }
            if c.value < 0x20 && c != "\n" && c != "\t" { i += 1; continue }
            current.unicodeScalars.append(c)
            i += 1
        }
        flush()
        // Drop trailing blank lines and spaces.
        while let last = runs.last, let ch = last.text.last, ch.isWhitespace {
            runs[runs.count - 1].text.removeLast()
            if runs[runs.count - 1].text.isEmpty { runs.removeLast() }
        }
        // And leading blank lines.
        while let first = runs.first, first.text.hasPrefix("\n") || first.text.isEmpty {
            if first.text.isEmpty { runs.removeFirst(); continue }
            runs[0].text.removeFirst()
        }
        return StyledText(runs: runs)
    }

    static func applySGR(_ params: String, to style: inout TermStyle) {
        let parts = params.isEmpty ? [0] : params.split(separator: ";", omittingEmptySubsequences: false).map { Int($0.split(separator: ":").first ?? "") ?? 0 }
        var k = 0
        while k < parts.count {
            let p = parts[k]
            switch p {
            case 0:
                // (A link ends with its own sequence, not with the colors.)
                let (link, isLinked) = (style.link, style.isLinked)
                style = TermStyle()
                style.link = link
                style.isLinked = isLinked
            case 1: style.bold = true
            case 2: style.faint = true
            case 3: style.italic = true
            case 4: style.underline = true
            case 7: style.inverse = true
            case 8: style.invisible = true
            case 9: style.strikethrough = true
            case 21, 22: style.bold = false; style.faint = false
            case 23: style.italic = false
            case 24: style.underline = false
            case 27: style.inverse = false
            case 28: style.invisible = false
            case 29: style.strikethrough = false
            case 30...37: style.fg = .palette(UInt8(p - 30))
            case 39: style.fg = .default
            case 40...47: style.bg = .palette(UInt8(p - 40))
            case 49: style.bg = .default
            case 90...97: style.fg = .palette(UInt8(p - 90 + 8))
            case 100...107: style.bg = .palette(UInt8(p - 100 + 8))
            case 38, 48, 58:
                var color: TermColor?
                if k + 2 < parts.count, parts[k + 1] == 5 {
                    color = .palette(UInt8(clamping: parts[k + 2]))
                    k += 2
                } else if k + 4 < parts.count, parts[k + 1] == 2 {
                    color = .rgb(UInt8(clamping: parts[k + 2]), UInt8(clamping: parts[k + 3]), UInt8(clamping: parts[k + 4]))
                    k += 4
                }
                if let color {
                    if p == 38 { style.fg = color } else if p == 48 { style.bg = color }
                }
            default: break
            }
            k += 1
        }
    }
}

extension TerminalEngine {
    /// The whole screen, scrollback first, as text with VT escape sequences: wrapped lines
    /// joined, cells never written to left out at the ends of lines.
    private func formatAsVT() -> String? {
        guard let terminal else { return nil }
        var formatter: GhosttyFormatter?
        guard ghostty_formatter_terminal_new(nil, &formatter, terminal) == GHOSTTY_SUCCESS, let formatter else { return nil }
        defer { ghostty_formatter_free(formatter) }
        var emit = GHOSTTY_FORMATTER_FORMAT_VT
        ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_EMIT, &emit)
        var yes = true
        ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_UNWRAP, &yes)
        ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_TRIM, &yes)
        var extras: GhosttyFormatterExtras = 0
        ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_EXTRAS, &extras)
        var ptr: UnsafeMutablePointer<UInt8>?
        var len = 0
        guard ghostty_formatter_format_alloc(formatter, nil, &ptr, &len) == GHOSTTY_SUCCESS, let ptr else { return nil }
        defer { ghostty_free(nil, ptr, len) }
        return String(decoding: UnsafeBufferPointer(start: ptr, count: len), as: UTF8.self)
    }

    /// Everything the program printed, scrollback included, as styled text: lines unwrapped,
    /// trailing blanks trimmed. (A full-screen program's alternate screen isn't part of it.)
    ///
    /// The library formats the screen as VT text, and that text is parsed back into runs.
    /// Reading the cells themselves would need no parser, but the library has no way to
    /// walk the whole screen's cells: each cell is a lookup that starts at the top of the
    /// scrollback, which at 50,000 lines takes several times as long as this does (up to
    /// a second, on the main thread, when a command ends). Worth doing again once the
    /// library can step from one cell or row to the next.
    public func captureOutput() -> StyledText {
        guard let vt = formatAsVT() else { return StyledText() }
        return StyledText.parse(vt: vt)
    }

    /// How many rows the terminal holds, scrollback included.
    public var totalRows: Int { Int(value(GHOSTTY_TERMINAL_DATA_TOTAL_ROWS, as: Int.self) ?? 0) }
}
