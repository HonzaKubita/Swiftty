import Foundation
import Testing
@testable import Swiftty

/// In these tests a line of a page is written as the text it is read from.
extension MarkdownText: ExpressibleByStringLiteral {
    public init(stringLiteral value: String) { self.init(value) }
}

@Suite struct MarkdownTests {
    private func kinds(_ text: String) -> [MarkdownBlock.Kind] { Markdown.parse(text).map(\.kind) }

    @Test func headingsParagraphsAndRules() {
        #expect(kinds("# One\n\nSome text\nover two lines.\n\n## Two ##\n---\nAfter\n\nSetext\n===\n") == [
            .heading(level: 1, text: "One"), .paragraph("Some text\nover two lines."),
            .heading(level: 2, text: "Two"), .rule, .paragraph("After"), .heading(level: 1, text: "Setext"),
        ])
        // "#hashtag" is text, and a paragraph ends where a heading starts.
        #expect(kinds("#hashtag\n### Real") == [.paragraph("#hashtag"), .heading(level: 3, text: "Real")])
    }

    @Test func codeKeepsItsLines() {
        #expect(kinds("```swift\nlet a = 1\n\n  # not a heading\n```\ntext") == [
            .code("let a = 1\n\n  # not a heading", language: "swift"), .paragraph("text"),
        ])
        // Code that is never closed runs to the end.
        #expect(kinds("~~~\nopen") == [.code("open", language: nil)])
    }

    @Test func lists() throws {
        let blocks = Markdown.parse("- one\n- two\n  continued\n  - inner\n- [x] done\n- [ ] todo\n\n3. three\n4. four\n")
        guard case .list(false, _, let items) = try #require(blocks.first).kind else { Issue.record("not a list"); return }
        #expect(items.count == 4 && items.map(\.done) == [nil, nil, true, false])
        #expect(items[0].blocks.map(\.kind) == [.paragraph("one")])
        // The second item holds its continued paragraph and a list of its own.
        #expect(items[1].blocks.count == 2 && items[1].blocks[0].kind == .paragraph("two\ncontinued"))
        guard case .list(false, _, let inner) = items[1].blocks[1].kind else { Issue.record("no inner list"); return }
        #expect(inner.map { $0.blocks.map(\.kind) } == [[.paragraph("inner")]])
        guard case .list(true, 3, let numbered) = try #require(blocks.last).kind else { Issue.record("not numbered"); return }
        #expect(numbered.count == 2)
        // Every block has an id of its own, however deep.
        func ids(_ blocks: [MarkdownBlock]) -> [Int] {
            blocks.flatMap { block -> [Int] in
                switch block.kind {
                case .list(_, _, let items): [block.id] + items.flatMap { ids($0.blocks) }
                case .quote(let inner): [block.id] + ids(inner)
                default: [block.id]
                }
            }
        }
        #expect(Set(ids(blocks)).count == ids(blocks).count)
    }

    @Test func quotesAndTables() {
        #expect(kinds("> quoted\n> - item\n\nafter") .count == 2)
        guard case .quote(let inner) = kinds("> quoted\n>\n> - item")[0] else { Issue.record("not a quote"); return }
        #expect(inner.count == 2 && inner[0].kind == .paragraph("quoted"))
        #expect(kinds("| Key | What |\n|---|:--|\n| `a\\|b` | one |\n| c |\ntext") == [
            .table(header: ["Key", "What"], rows: [["`a|b`", "one"], ["c", ""]]), .paragraph("text"),
        ])
        // A line with a bar but no rule under it is a paragraph.
        #expect(kinds("a | b\nc") == [.paragraph("a | b\nc")])
    }

    @Test func inlineStyles() {
        let styled = Markdown.inline("**bold** and `code` and [a link](https://example.com) ![logo](x.png)")
        #expect(String(styled.characters) == "bold and code and a link logo")
        #expect(styled.runs.contains { $0.link?.absoluteString == "https://example.com" })
        #expect(styled.runs.contains { $0.inlinePresentationIntent?.contains(.code) == true })
        // Text that isn't Markdown comes through as it is.
        #expect(String(Markdown.inline("5 * 3 < 20 & more_text_here").characters) == "5 * 3 < 20 & more_text_here")
    }

    @Test func picturesInALine() {
        // A picture's description stands for it, as a link to the picture.
        let styled = Markdown.inline("see ![the logo](https://example.com/logo.png) here")
        #expect(String(styled.characters) == "see the logo here")
        #expect(styled.runs.contains { $0.link?.absoluteString == "https://example.com/logo.png" } && !styled.runs.contains { $0.imageURL != nil })
        // A picture that is itself a link goes where the link goes.
        let badge = Markdown.inline("[![build](badge.svg)](https://example.com/ci)")
        #expect(String(badge.characters) == "build" && badge.runs.allSatisfy { $0.link?.absoluteString == "https://example.com/ci" })
        // One without a description is called by its file's name, whatever stands around it.
        let bare = Markdown.inline("**before** ![](shots/one.png) and ![](https://example.com/two.png) `after`")
        #expect(String(bare.characters) == "before one.png and two.png after")
        #expect(bare.runs.contains { $0.link?.absoluteString == "shots/one.png" } && bare.runs.contains { $0.link?.absoluteString == "https://example.com/two.png" })
        #expect(bare.runs.contains { $0.inlinePresentationIntent?.contains(.code) == true } && !String(bare.characters).contains("\u{FFFC}"))
        // "![" that is code, or just text, is left as it was written.
        #expect(String(Markdown.inline("use `items![0]` and `![x](y)`").characters) == "use items![0] and ![x](y)")
        #expect(String(Markdown.inline("wow![really]").characters) == "wow![really]")
    }

    @Test func aLinesStylesAreWorkedOutWhenThePageIsRead() async throws {
        let blocks = Markdown.parse("# A **bold** title\n\nSome `code` here.\n\n| Key |\n|---|\n| [a](https://example.com) |\n")
        guard case .heading(1, let title) = try #require(blocks.first).kind else { Issue.record("not a heading"); return }
        // The block holds the line as it was written and as it is drawn.
        #expect(title.source == "A **bold** title" && String(title.styled.characters) == "A bold title")
        guard case .paragraph(let text) = blocks[1].kind else { Issue.record("not a paragraph"); return }
        #expect(text.styled.runs.contains { $0.inlinePresentationIntent?.contains(.code) == true })
        guard case .table(let header, let rows) = blocks[2].kind else { Issue.record("not a table"); return }
        #expect(String(header[0].styled.characters) == "Key" && rows[0][0].styled.runs.contains { $0.link?.absoluteString == "https://example.com" })
        // Two lines written the same are the same, and reading away from the main thread gives the same page.
        #expect(MarkdownText("*x*") == "*x*" && MarkdownText("*x*") != "x")
        let list = "- one\n- two\n\n> quoted\n"
        #expect(await Markdown.read(list) == Markdown.parse(list))
    }
}
