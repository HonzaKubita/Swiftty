import AppKit
import SwiftUI

/// A line of text in a Markdown page: as it was written, and with its bold, italics, links
/// and `code` applied (worked out once, when the page is read, not each time it is drawn).
struct MarkdownText: Equatable, Sendable {
    let source: String
    let styled: AttributedString

    init(_ source: String) {
        self.source = source
        styled = Markdown.inline(source)
    }

    // (How it is styled follows from how it was written.)
    static func == (a: MarkdownText, b: MarkdownText) -> Bool { a.source == b.source }
}

/// One piece of a Markdown page: a heading, a paragraph, a list…
struct MarkdownBlock: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case heading(level: Int, text: MarkdownText)
        case paragraph(MarkdownText)
        case code(String, language: String?)
        case quote([MarkdownBlock])
        case list(ordered: Bool, start: Int, items: [Item])
        case table(header: [MarkdownText], rows: [[MarkdownText]])
        case rule
    }

    struct Item: Equatable, Sendable {
        /// nil for a plain item; true or false for a task ("- [x] done").
        var done: Bool?
        var blocks: [MarkdownBlock]
    }

    var id: Int
    var kind: Kind
}

/// Reads Markdown into blocks. The common things people write in a README: headings,
/// paragraphs, lists (nested, numbered, tasks), code, quotes, tables and rules. What goes
/// inside a line (bold, links, `code`) is left to Foundation's own Markdown reading.
enum Markdown {
    static func parse(_ text: String) -> [MarkdownBlock] {
        var next = 0
        return blocks(text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n"), &next)
    }

    /// The same, read away from the main thread: a page can be long.
    @concurrent static func read(_ text: String) async -> [MarkdownBlock] {
        parse(text)
    }

    private static func blocks(_ lines: [String], _ next: inout Int) -> [MarkdownBlock] {
        var out: [MarkdownBlock] = []
        func add(_ kind: MarkdownBlock.Kind) {
            out.append(MarkdownBlock(id: next, kind: kind))
            next += 1
        }
        var i = 0
        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { i += 1; continue }

            // ``` or ~~~ code, to the line that closes it.
            if let fence = fence(trimmed) {
                var code: [String] = []
                i += 1
                while i < lines.count, !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix(fence.marker) {
                    code.append(lines[i])
                    i += 1
                }
                i += 1
                add(.code(code.joined(separator: "\n"), language: fence.language))
                continue
            }
            if let heading = heading(trimmed) {
                add(.heading(level: heading.level, text: MarkdownText(heading.text)))
                i += 1
                continue
            }
            if isRule(trimmed) {
                add(.rule)
                i += 1
                continue
            }
            if trimmed.hasPrefix(">") {
                var inner: [String] = []
                while i < lines.count {
                    let quoted = lines[i].trimmingCharacters(in: .whitespaces)
                    guard quoted.hasPrefix(">") else { break }
                    let rest = quoted.dropFirst()
                    inner.append(String(rest.hasPrefix(" ") ? rest.dropFirst() : rest))
                    i += 1
                }
                add(.quote(blocks(inner, &next)))
                continue
            }
            if i + 1 < lines.count, trimmed.contains("|"), isTableRule(lines[i + 1]) {
                let header = cells(trimmed)
                var rows: [[String]] = []
                i += 2
                while i < lines.count, lines[i].contains("|"), !lines[i].trimmingCharacters(in: .whitespaces).isEmpty {
                    var row = cells(lines[i])
                    row += Array(repeating: "", count: max(0, header.count - row.count))
                    rows.append(Array(row.prefix(header.count)))
                    i += 1
                }
                add(.table(header: header.map { MarkdownText($0) }, rows: rows.map { row in row.map { MarkdownText($0) } }))
                continue
            }
            if let first = marker(line) {
                var items: [MarkdownBlock.Item] = []
                while i < lines.count, let item = marker(lines[i]), item.ordered == first.ordered, item.indent == first.indent {
                    // The item: its first line, then the lines that belong to it (indented
                    // under its text, or continuing its paragraph).
                    var body = [item.text]
                    i += 1
                    var sawBlank = false
                    while i < lines.count {
                        let following = lines[i]
                        let indent = following.prefix { $0 == " " || $0 == "\t" }.count
                        if following.trimmingCharacters(in: .whitespaces).isEmpty {
                            sawBlank = true
                            body.append("")
                            i += 1
                        } else if indent >= item.content {
                            body.append(String(following.dropFirst(item.content)))
                            i += 1
                        } else if !sawBlank, marker(following) == nil, !startsBlock(following) {
                            body.append(following.trimmingCharacters(in: .whitespaces))
                            i += 1
                        } else {
                            break
                        }
                    }
                    while body.last == "" { body.removeLast() }
                    var done: Bool?
                    for (box, value) in [("[ ] ", false), ("[x] ", true), ("[X] ", true)] where body[0].hasPrefix(box) {
                        done = value
                        body[0] = String(body[0].dropFirst(4))
                    }
                    items.append(.init(done: done, blocks: blocks(body, &next)))
                }
                add(.list(ordered: first.ordered, start: first.number, items: items))
                continue
            }

            // A paragraph: lines up to a blank one or something that starts a block.
            var paragraph = [trimmed]
            i += 1
            while i < lines.count {
                let following = lines[i].trimmingCharacters(in: .whitespaces)
                if following.isEmpty { break }
                // A line of === or --- under it makes it a heading.
                if paragraph.count == 1, following.allSatisfy({ $0 == "=" }) || (following.allSatisfy({ $0 == "-" }) && following.count >= 2) {
                    add(.heading(level: following.hasPrefix("=") ? 1 : 2, text: MarkdownText(paragraph[0])))
                    paragraph = []
                    i += 1
                    break
                }
                if startsBlock(lines[i]) || marker(lines[i]) != nil { break }
                paragraph.append(following)
                i += 1
            }
            if !paragraph.isEmpty { add(.paragraph(MarkdownText(paragraph.joined(separator: "\n")))) }
        }
        return out
    }

    private static func fence(_ line: String) -> (marker: String, language: String?)? {
        for marker in ["```", "~~~"] where line.hasPrefix(marker) {
            let language = line.drop { $0 == marker.first }.trimmingCharacters(in: .whitespaces)
            return (marker, language.isEmpty ? nil : language.components(separatedBy: .whitespaces).first)
        }
        return nil
    }

    private static func heading(_ line: String) -> (level: Int, text: String)? {
        let level = line.prefix { $0 == "#" }.count
        guard (1...6).contains(level), line.count == level || line.dropFirst(level).first == " " else { return nil }
        var text = line.dropFirst(level).trimmingCharacters(in: .whitespaces)
        // "## Title ##"
        while text.hasSuffix("#") { text.removeLast() }
        return (level, text.trimmingCharacters(in: .whitespaces))
    }

    private static func isRule(_ line: String) -> Bool {
        let marks = line.filter { $0 != " " }
        guard marks.count >= 3, let first = marks.first, "-*_".contains(first) else { return false }
        return marks.allSatisfy { $0 == first }
    }

    private static func isTableRule(_ line: String) -> Bool {
        let line = line.trimmingCharacters(in: .whitespaces)
        guard line.contains("-"), line.contains("|") || line.contains(":") else { return false }
        return line.allSatisfy { "|:- ".contains($0) }
    }

    private static func cells(_ line: String) -> [String] {
        var line = line.trimmingCharacters(in: .whitespaces)
        if line.hasPrefix("|") { line.removeFirst() }
        if line.hasSuffix("|"), !line.hasSuffix("\\|") { line.removeLast() }
        var out: [String] = [""]
        var escaped = false
        for character in line {
            if escaped { out[out.count - 1].append(character); escaped = false }
            else if character == "\\" { escaped = true; out[out.count - 1].append(character) }
            else if character == "|" { out.append("") }
            else { out[out.count - 1].append(character) }
        }
        return out.map { $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "\\|", with: "|") }
    }

    /// A list item's start: how far it is indented, where its text begins, and the text.
    private static func marker(_ line: String) -> (indent: Int, content: Int, ordered: Bool, number: Int, text: String)? {
        let indent = line.prefix { $0 == " " }.count
        let rest = line.dropFirst(indent)
        guard let first = rest.first else { return nil }
        var width = 0
        var ordered = false
        var number = 1
        if "-*+".contains(first) {
            width = 1
        } else {
            let digits = rest.prefix { $0.isNumber }
            guard !digits.isEmpty, digits.count <= 9, let after = rest.dropFirst(digits.count).first, ".)".contains(after) else { return nil }
            width = digits.count + 1
            ordered = true
            number = Int(digits) ?? 1
        }
        let after = rest.dropFirst(width)
        guard after.isEmpty || after.first == " " else { return nil }
        // "- - -" and "***" are rules, not lists.
        if isRule(line.trimmingCharacters(in: .whitespaces)) { return nil }
        let spaces = min(max(after.prefix { $0 == " " }.count, 1), 4)
        return (indent, indent + width + spaces, ordered, number, String(after.dropFirst(min(spaces, after.count))))
    }

    private static func startsBlock(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return fence(trimmed) != nil || heading(trimmed) != nil || isRule(trimmed) || trimmed.hasPrefix(">")
    }

    /// A line's text with its bold, italics, links and `code` applied.
    static func inline(_ text: String) -> AttributedString {
        var options = AttributedString.MarkdownParsingOptions()
        options.interpretedSyntax = .inlineOnlyPreservingWhitespace
        options.failurePolicy = .returnPartiallyParsedIfPossible
        guard var styled = try? AttributedString(markdown: text, options: options) else { return AttributedString(text) }
        // (From the end, so that a run whose text is replaced doesn't move the ones still to come.)
        for run in styled.runs.reversed() {
            if run.inlinePresentationIntent?.contains(.code) == true {
                styled[run.range].font = .system(.body, design: .monospaced)
                styled[run.range].backgroundColor = Color.primary.opacity(0.08)
            }
            // An image can't be shown in a line of text: its description stands for it, as a
            // link; and for one without a description, its file's name.
            if let image = run.imageURL {
                var attributes = run.attributes
                attributes.imageURL = nil
                if attributes.link == nil { attributes.link = image }
                let description = String(styled[run.range].characters)
                let shown = description == "\u{FFFC}" ? image.lastPathComponent : description
                styled.replaceSubrange(run.range, with: AttributedString(shown, attributes: attributes))
            }
        }
        return styled
    }
}

/// A Markdown text as a page: native text and controls, selectable, with links that open.
struct MarkdownPage: View {
    let text: String
    /// The text as blocks: read once for each text, not each time the page is drawn.
    @State private var blocks: [MarkdownBlock] = []

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                ForEach(blocks) { MarkdownBlockView(block: $0) }
            }
            .frame(maxWidth: 760, alignment: .leading)
            .padding(.horizontal, 28)
            .padding(.vertical, 22)
            .frame(maxWidth: .infinity)
        }
        .textSelection(.enabled)
        .environment(\.openURL, OpenURLAction { url in
            // Links to the web open in the browser; a link to another file has nowhere to go from here.
            guard ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") else { return .discarded }
            NSWorkspace.shared.open(url)
            return .handled
        })
        .task(id: text) {
            let read = await Markdown.read(text)
            // (Not when the text changed meanwhile: the reading of the newer text is the one to show.)
            if !Task.isCancelled { blocks = read }
        }
    }
}

private struct MarkdownBlockView: View {
    let block: MarkdownBlock

    var body: some View {
        switch block.kind {
        case .heading(let level, let text):
            VStack(alignment: .leading, spacing: 6) {
                Text(text.styled)
                    .font(.system(size: [26, 21, 17, 15, 14, 13][min(level, 6) - 1], weight: level <= 2 ? .bold : .semibold))
                    .foregroundStyle(level == 6 ? .secondary : .primary)
                if level <= 2 { Divider() }
            }
            .padding(.top, level <= 2 ? 8 : 2)
        case .paragraph(let text):
            Text(text.styled)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
        case .code(let code, _):
            ScrollView(.horizontal, showsIndicators: false) {
                Text(verbatim: code)
                    .font(.system(size: 12, design: .monospaced))
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
        case .quote(let blocks):
            HStack(alignment: .top, spacing: 12) {
                RoundedRectangle(cornerRadius: 1.5).fill(.tertiary).frame(width: 3)
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(blocks) { MarkdownBlockView(block: $0) }
                }
                .foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
        case .list(let ordered, let start, let items):
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Group {
                            if let done = item.done {
                                Image(systemName: done ? "checkmark.square.fill" : "square")
                                    .foregroundStyle(done ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                            } else if ordered {
                                Text(verbatim: "\(start + index).").monospacedDigit().foregroundStyle(.secondary)
                            } else {
                                Text(verbatim: "•").foregroundStyle(.secondary)
                            }
                        }
                        .frame(minWidth: 18, alignment: .trailing)
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(item.blocks) { MarkdownBlockView(block: $0) }
                        }
                    }
                }
            }
        case .table(let header, let rows):
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 7) {
                GridRow {
                    ForEach(Array(header.enumerated()), id: \.offset) { Text($1.styled).fontWeight(.semibold) }
                }
                Divider()
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    GridRow {
                        ForEach(Array(row.enumerated()), id: \.offset) {
                            Text($1.styled).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Divider()
                }
            }
            .padding(12)
            .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 8))
        case .rule:
            Divider().padding(.vertical, 4)
        }
    }
}
