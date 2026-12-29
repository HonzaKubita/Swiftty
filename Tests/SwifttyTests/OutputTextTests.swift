import AppKit
import Testing
@testable import Swiftty
@testable import TerminalKit

/// The links in a finished command's output.
@MainActor
struct OutputTextTests {
    private func output(_ vt: String) -> NSAttributedString { OutputStyler.attributed(StyledText.parse(vt: vt), dark: false) }

    private func linked(_ text: String, to address: String) -> String { "\u{1b}]8;;\(address)\u{1b}\\\(text)\u{1b}]8;;\u{1b}\\" }

    /// The address a click on the first place `text` is found opens.
    private func link(on text: String, in output: NSAttributedString) -> String? {
        (output.attribute(.link, at: (output.string as NSString).range(of: text).location, effectiveRange: nil) as? URL)?.absoluteString
    }

    @Test func addressesAndLinksBehindTextAreLinks() {
        let out = output("see https://example.com/a or " + linked("this", to: "https://example.com/b"))
        #expect(link(on: "https", in: out) == "https://example.com/a")
        #expect(link(on: "this", in: out) == "https://example.com/b")
        #expect(link(on: "see", in: out) == nil)
    }

    @Test func anAddressTheProgramLinkedAPartOfKeepsThatLink() {
        let out = output("https://example.com" + linked("/path", to: "https://example.com/other"))
        #expect(link(on: "/path", in: out) == "https://example.com/other")
        #expect(link(on: "https", in: out) == nil)
    }

    @Test func anAddressWithAnotherKindOfLinkBehindItIsNotALink() {
        #expect(link(on: "https", in: output(linked("https://example.com", to: "file:///etc/passwd"))) == nil)
    }

    /// The text view "Show All" has, but for opening the browser.
    private final class ShowAll: FindingTextView {
        var opened: [String] = []
        override func open(_ link: Any, at index: Int) { opened.append((link as? URL)?.absoluteString ?? "") }
    }

    /// What a click on the first place `text` is found opens. Not `plain`: with ⌘, or from
    /// "Open Link" or VoiceOver.
    private func click(on text: String, in output: NSAttributedString, plain: Bool = true) throws -> [String] {
        let index = (output.string as NSString).range(of: text).location
        let link = try #require(output.attribute(.link, at: index, effectiveRange: nil))
        let block = OutputTextView(usingTextLayoutManager: false), all = ShowAll(usingTextLayoutManager: false)
        var opened: [String] = []
        block.links = LinkActions(open: { opened.append($0.absoluteString) }, menu: { _ in [] })
        for view in [block, all] {
            view.textStorage?.setAttributedString(output)
            view.isPlainClick = plain
            view.clicked(onLink: link, at: index)
        }
        #expect(all.opened == opened)
        return opened
    }

    @Test func aLinkThatSaysItGoesElsewhereOpensOnlyWithCommand() throws {
        let out = output(linked("Log in at https://github.com/login", to: "https://evil.example") + "\n" + linked("here", to: "https://example.com/b"))
        for text in ["https", "Log"] {
            #expect(try click(on: text, in: out) == [])
            #expect(try click(on: text, in: out, plain: false) == ["https://evil.example"])
        }
        #expect(try click(on: "here", in: out) == ["https://example.com/b"])
        #expect(out.attribute(.toolTip, at: 0, effectiveRange: nil) as? String == "https://evil.example\n⌘-click to open")
        #expect(out.attribute(.toolTip, at: out.length - 1, effectiveRange: nil) as? String == "https://example.com/b")
    }
}
