import Foundation
import Testing
@testable import Swiftty

/// The editor's and the viewer's rules, without a window: what is saved when, what can be
/// switched to, when closing asks first.
@MainActor @Suite struct DocumentTests {
    /// A tab that keeps what is written to it, and can be told to fail.
    @MainActor final class Disk {
        var files: [String: String] = [:]
        var failure: String?
        var closed = 0
        var discarded = 0
        var copies = 0
        var remote = false

        var tab: DocumentSession.Tab {
            DocumentSession.Tab(
                write: { text, path in
                    if let failure = self.failure { return failure }
                    self.files[path] = text
                    return nil
                },
                localFile: { document, progress in
                    self.copies += 1
                    progress(0.5)
                    return self.failure == nil ? URL(fileURLWithPath: "/copies/\(self.copies)/" + document.name) : nil
                },
                discardCopy: { _ in self.discarded += 1 },
                close: { self.closed += 1 },
                isRemote: remote, machineName: remote ? "server" : "this Mac")
        }
    }

    private func editing(_ name: String, text: String?, on disk: Disk) -> DocumentSession {
        DocumentSession(OpenDocument(path: "/w/" + name, shownPath: "~/" + name, text: text ?? "", isNew: text == nil, mode: .edit), tab: disk.tab)
    }

    @Test func editingSavingAndClosing() async {
        let disk = Disk()
        let session = editing("notes.txt", text: "one\n", on: disk)
        #expect(!session.isEdited && !session.canSave && !session.canSwitch)
        session.text += "two\n"
        #expect(session.isEdited && session.canSave)
        // Closing with changes asks first; cancelling leaves everything as it was.
        session.requestClose()
        #expect(session.askingToClose && disk.closed == 0)
        session.askingToClose = false
        #expect(await session.save() && disk.files == ["/w/notes.txt": "one\ntwo\n"])
        #expect(!session.isEdited && !session.canSave)
        session.requestClose()
        #expect(!session.askingToClose && disk.closed == 1)
    }

    @Test func aSaveThatFailsKeepsTheChanges() async {
        let disk = Disk()
        let session = editing("notes.txt", text: "one", on: disk)
        session.text = "changed"
        disk.failure = "permission denied"
        #expect(await session.save() == false)
        #expect(session.problem == "permission denied" && session.isEdited && disk.files.isEmpty)
        disk.failure = nil
        #expect(await session.save() && session.problem == nil && disk.files["/w/notes.txt"] == "changed")
    }

    @Test func aNewFileIsMadeBySaving() async {
        let disk = Disk()
        let session = editing("new.txt", text: nil, on: disk)
        // Nothing typed yet: it can still be saved (as an empty file), and closing doesn't ask.
        #expect(session.isNew && session.canSave && !session.isEdited)
        #expect(await session.save() && disk.files == ["/w/new.txt": ""] && !session.isNew && !session.canSave)
        let other = editing("other.txt", text: nil, on: disk)
        other.requestClose()
        #expect(disk.closed == 1 && disk.files["/w/other.txt"] == nil)
    }

    @Test func whatViewShows() {
        func mode(_ name: String, text: String?) -> OpenDocument.Mode {
            OpenDocument.viewing(path: "/w/" + name, shownPath: name, text: text, size: 1).mode
        }
        #expect(mode("README.md", text: "# hi") == .markdown && mode("notes.MARKDOWN", text: "x") == .markdown)
        // Values are a table, other text is text to read.
        #expect(mode("a.csv", text: "a,b") == .table && mode("a.tsv", text: "a\tb") == .table)
        #expect(mode("data.json", text: "{}") == .text && mode("LICENSE", text: "x") == .text && mode("main.swift", text: "x") == .text)
        // What isn't text, and text that draws something, is shown the way Quick Look shows it.
        #expect(mode("photo.png", text: nil) == .preview && mode("odd.md", text: nil) == .preview && mode("a.csv", text: nil) == .preview)
        #expect(mode("drawing.svg", text: "<svg/>") == .preview && mode("page.html", text: "<p>") == .preview && mode("letter.rtf", text: "{}") == .preview)
    }

    @Test func switchingBetweenLookingAndEditing() async {
        let disk = Disk()
        // A Markdown file: the page follows what is typed, saved or not, and can be saved from either side.
        let page = DocumentSession(.viewing(path: "/w/README.md", shownPath: "~/README.md", text: "# One", size: 5), tab: disk.tab)
        #expect(page.mode == .markdown && page.canSwitch && page.lookingMode == .markdown)
        page.mode = .edit
        page.text = "# Two"
        #expect(!page.mustSaveToLook)
        page.mode = .markdown
        #expect(page.canSave)
        page.requestClose()
        #expect(page.askingToClose)
        #expect(await page.save() && disk.files["/w/README.md"] == "# Two")

        // Plain text and tables follow what is typed too.
        let json = DocumentSession(.viewing(path: "/w/data.json", shownPath: "~/data.json", text: "{}", size: 2), tab: disk.tab)
        #expect(json.mode == .text && json.canSwitch)
        json.mode = .edit
        json.text = "[]"
        #expect(!json.mustSaveToLook)

        // A picture written as text: the viewer shows the file itself, so changes are saved before looking.
        let data = DocumentSession(.viewing(path: "/w/drawing.svg", shownPath: "~/drawing.svg", text: "<svg/>", size: 6), tab: disk.tab)
        #expect(data.mode == .preview && data.canSwitch && data.lookingMode == .preview)
        await data.prepareToLook()
        #expect(data.local?.lastPathComponent == "drawing.svg" && disk.copies == 1)
        data.mode = .edit
        data.text = "<svg></svg>"
        #expect(data.mustSaveToLook)
        _ = await data.save()
        #expect(!data.mustSaveToLook)

        // A picture has nothing to switch to; a file opened with edit switches only when it is Markdown.
        #expect(!DocumentSession(.viewing(path: "/w/a.png", shownPath: "a.png", text: nil, size: 9), tab: disk.tab).canSwitch)
        #expect(!editing("notes.txt", text: "x", on: disk).canSwitch && editing("notes.md", text: "x", on: disk).canSwitch)
    }

    @Test func separatedValues() {
        #expect(SeparatedValues.rows("name,qty\napple,3\r\n\npear,5", separator: ",") == [["name", "qty"], ["apple", "3"], ["pear", "5"]])
        // Quotes hold separators, line breaks and quotes; empty values stay.
        #expect(SeparatedValues.rows("a,\"b, c\",\"say \"\"hi\"\"\"\n\"two\nlines\",,\n", separator: ",")
                == [["a", "b, c", "say \"hi\""], ["two\nlines", "", ""]])
        #expect(SeparatedValues.rows("a\tb,c\n1\t2", separator: "\t") == [["a", "b,c"], ["1", "2"]])
        #expect(SeparatedValues.rows("", separator: ",").isEmpty)
    }

    @Test func aServersFileIsBroughtOverAndItsCopyDropped() async {
        let disk = Disk()
        disk.remote = true
        let session = DocumentSession(.viewing(path: "/srv/drawing.svg", shownPath: "/srv/drawing.svg", text: "<svg/>", size: 6), tab: disk.tab)
        await session.prepareToLook()
        #expect(session.local != nil && session.fetched == 0.5 && !session.fetchFailed && session.isRemote)
        // Looking again doesn't bring it over a second time; saving a change makes the copy old.
        await session.prepareToLook()
        #expect(disk.copies == 1)
        session.mode = .edit
        session.text = "<svg></svg>"
        #expect(await session.save() && session.local == nil && disk.discarded == 1)
        session.mode = .preview
        await session.prepareToLook()
        #expect(disk.copies == 2)
        session.close()
        #expect(disk.discarded == 2 && disk.closed == 1)

        // A file that can't be brought over says so.
        disk.failure = "gone"
        let lost = DocumentSession(.viewing(path: "/srv/a.png", shownPath: "/srv/a.png", text: nil, size: 9), tab: disk.tab)
        await lost.prepareToLook()
        #expect(lost.local == nil && lost.fetchFailed)
    }
}
