import Foundation
import GhosttyVt

/// Text the input system is still composing: a dead key's accent waiting for its letter,
/// an input method's syllables before they are chosen. The program hasn't been sent it yet.
struct MarkedText: Equatable {
    var text = ""
    /// The part of it the input system has selected, in UTF-16 units (as AppKit counts).
    var selection = NSRange(location: 0, length: 0)

    var isEmpty: Bool { text.isEmpty }
    /// Its length in UTF-16 units.
    var length: Int { text.utf16.count }

    /// One character of it, and the cells it takes in the grid.
    struct Glyph: Equatable {
        var text: String
        var columns: Int
        var utf16: Range<Int>
    }

    /// Its characters, split and measured the way the terminal does when text is written to it.
    var glyphs: [Glyph] {
        let scalars = Array(text.unicodeScalars)
        var glyphs: [Glyph] = []
        var index = 0, utf16 = 0
        scalars.map(\.value).withUnsafeBufferPointer { codepoints in
            while index < codepoints.count {
                var width: UInt8 = 0
                let count = ghostty_unicode_grapheme_width(codepoints.baseAddress! + index, codepoints.count - index, &width)
                var cluster = String.UnicodeScalarView()
                cluster.append(contentsOf: scalars[index..<index + count])
                let text = String(cluster)
                // A mark with nothing to sit on has no width of its own; it still has to show.
                glyphs.append(Glyph(text: text, columns: max(1, Int(width)), utf16: utf16..<utf16 + text.utf16.count))
                index += count
                utf16 += text.utf16.count
            }
        }
        return glyphs
    }
}

/// Marked text placed in a frame: on the cursor's row, from the cursor on, moved left
/// when it would otherwise run past the right edge.
struct MarkedTextLayout: Equatable {
    struct Placed: Equatable {
        var glyph: MarkedText.Glyph
        /// Negative when the text is longer than the row and this part is off its left edge.
        var column: Int
    }

    /// Viewport row.
    var row: Int
    var glyphs: [Placed]
    /// Where the caret is: after the selected part.
    var caretColumn: Int

    /// The columns that `range` of the marked text (UTF-16 units) takes; empty at the
    /// place where the range starts when it has no length.
    func columns(for range: NSRange) -> Range<Int> {
        let covered = glyphs.filter { $0.glyph.utf16.lowerBound < NSMaxRange(range) && $0.glyph.utf16.upperBound > range.location }
        if let first = covered.first, let last = covered.last { return first.column..<last.column + last.glyph.columns }
        let column = glyphs.first { $0.glyph.utf16.lowerBound >= range.location }?.column
            ?? glyphs.last.map { $0.column + $0.glyph.columns } ?? caretColumn
        return column..<column
    }

    /// Where in the marked text (UTF-16 units) the character in `column` starts.
    func utf16Index(atColumn column: Int) -> Int? {
        glyphs.first { ($0.column..<$0.column + $0.glyph.columns).contains(column) }?.glyph.utf16.lowerBound
    }
}

extension TerminalFrame {
    /// Where `marked` goes in this frame; nil when there is nothing to place or the cursor
    /// isn't in the viewport.
    func layout(of marked: MarkedText) -> MarkedTextLayout? {
        guard !marked.isEmpty, cursor.isInViewport, columns > 0 else { return nil }
        let glyphs = marked.glyphs
        let width = glyphs.reduce(0) { $0 + $1.columns }
        let caretIndex = NSMaxRange(marked.selection)
        let beforeCaret = glyphs.filter { $0.utf16.lowerBound < caretIndex }.reduce(0) { $0 + $1.columns }
        // From the cursor on, or ending at the right edge when that is too far right.
        // Longer than the row, its start is off the left edge: the end and the caret
        // are what is being typed, so they stay in sight.
        var column = min(cursor.x, columns - width)
        if column + beforeCaret < 0 { column = -beforeCaret }
        let caretColumn = column + beforeCaret
        var placed: [MarkedTextLayout.Placed] = []
        for glyph in glyphs {
            placed.append(.init(glyph: glyph, column: column))
            column += glyph.columns
        }
        return MarkedTextLayout(row: cursor.y, glyphs: placed, caretColumn: caretColumn)
    }

    /// The frame with marked text drawn over the cells it covers, underlined, and the
    /// cursor where its caret is.
    func showing(_ marked: MarkedTextLayout) -> TerminalFrame {
        var frame = self
        let index = marked.row - firstRow
        guard cells.indices.contains(index) else { return frame }
        var row = cells[index]
        func blank(_ column: Int) {
            guard row.indices.contains(column) else { return }
            row[column].codepoint = 0
            row[column].cluster = nil
            row[column].wide = false
        }
        // Only what is wholly inside the row is drawn.
        let visible = marked.glyphs.filter { $0.column >= 0 && $0.column + $0.glyph.columns <= row.count }
        // A wide character whose second cell the text starts on is cut in half: it goes.
        if let first = visible.first?.column, first > 0, row[first - 1].wide {
            blank(first - 1)
        }
        for placed in visible {
            let scalars = placed.glyph.text.unicodeScalars
            row[placed.column] = FrameCell(
                codepoint: scalars.first?.value ?? 0,
                cluster: scalars.count > 1 ? placed.glyph.text : nil,
                fg: foreground, bg: nil, flags: 0, underline: 1,
                wide: placed.glyph.columns == 2, selected: false)
            if placed.glyph.columns == 2 { blank(placed.column + 1) }
        }
        frame.cells[index] = row
        frame.cursor.x = min(max(marked.caretColumn, 0), columns - 1)
        return frame
    }
}
