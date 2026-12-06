import AppKit
import Foundation
import Testing
@testable import Swiftty

extension DocumentSession {
    /// Stands for typing, where a test has no editor: the text the editor shows becomes another.
    func retype(_ text: String) {
        storage.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: text)
    }
}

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
        /// Runs while a file is being written, before the write is over.
        var whileWriting: () -> Void = {}

        var tab: DocumentSession.Tab {
            DocumentSession.Tab(
                write: { text, path in
                    self.whileWriting()
                    if let failure = self.failure { return failure }
                    self.files[path] = text
                    return nil
                },
                localFile: { document, progress in
                    self.copies += 1
                    progress(0.5)
                    if let failure = self.failure { throw PaneModel.CopyFailure(why: failure) }
                    return URL(fileURLWithPath: "/copies/\(self.copies)/" + document.name)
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
        session.retype("one\ntwo\n")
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

    /// The editor's text view on a session, made the way the viewer makes it (it needs no window).
    private func editor(of session: DocumentSession) -> (view: FindingTextView, delegate: EditorText.Coordinator) {
        let delegate = EditorText.Coordinator(undo: session.undo)
        return (EditorText.textView(on: session.storage, delegate: delegate), delegate)
    }

    @Test func theEditorTypesStraightIntoTheSession() async {
        let disk = Disk()
        let session = editing("notes.txt", text: "one\n", on: disk)
        let editor = editor(of: session)
        // The view shows the session's own storage: what is typed is in the session at once.
        #expect(editor.view.textStorage === session.storage && editor.view.string == "one\n" && !session.isEdited)
        editor.view.insertText("two\n", replacementRange: NSRange(location: 4, length: 0))
        #expect(session.text == "one\ntwo\n" && session.isEdited && session.canSave)
        #expect(await session.save() && disk.files["/w/notes.txt"] == "one\ntwo\n" && !session.isEdited)
        // Typing the same number of letters is a change too; typing back what is saved is none.
        editor.view.insertText("TWO", replacementRange: NSRange(location: 4, length: 3))
        #expect(session.text == "one\nTWO\n" && session.isEdited)
        editor.view.insertText("two", replacementRange: NSRange(location: 4, length: 3))
        #expect(!session.isEdited && !session.canSave)
        session.requestClose()
        #expect(!session.askingToClose && disk.closed == 1)
    }

    @Test func undoIsTheSessionsOwn() async {
        let disk = Disk()
        let session = editing("notes.txt", text: "one", on: disk)
        var editor = editor(of: session)
        // The text view undoes with the session's undo, not with a window's (the prompt's).
        #expect(editor.view.undoManager === session.undo && !session.undo.canUndo)
        editor.view.insertText(" two", replacementRange: NSRange(location: 3, length: 0))
        #expect(session.undo.canUndo && session.isEdited)
        // Undone, the text is what is in the file again: nothing to save, and closing wouldn't ask.
        session.undo.undo()
        #expect(session.text == "one" && !session.isEdited && !session.canSave && session.undo.canRedo)
        session.undo.redo()
        #expect(session.text == "one two" && session.isEdited)
        #expect(await session.save() && disk.files["/w/notes.txt"] == "one two" && !session.isEdited)
        // Undo after a save: what is shown differs from the file again, and saving writes what is shown.
        session.undo.undo()
        #expect(session.text == "one" && session.isEdited)
        #expect(await session.save() && disk.files["/w/notes.txt"] == "one" && !session.isEdited)

        // From Edit to View the text view goes and leaves the storage as it found it; back in
        // Edit another one comes, and the way back and forth is still there.
        EditorText.detach(editor.view)
        #expect(session.storage.layoutManagers.isEmpty && session.text == "one")
        editor = self.editor(of: session)
        #expect(session.storage.layoutManagers.count == 1 && editor.view.string == "one" && session.undo.canRedo)
        session.undo.redo()
        #expect(editor.view.string == "one two" && session.isEdited)
        editor.view.insertText("!", replacementRange: NSRange(location: 7, length: 0))
        #expect(session.text == "one two!")
        session.undo.undo()
        #expect(session.text == "one two")
    }

    @Test func whatIsTypedDuringASaveIsStillToBeSaved() async {
        let disk = Disk()
        let session = editing("notes.txt", text: "one", on: disk)
        session.retype("two")
        disk.whileWriting = { session.retype("three") }
        #expect(await session.save() && disk.files["/w/notes.txt"] == "two")
        #expect(session.isEdited && session.canSave)
        disk.whileWriting = {}
        #expect(await session.save() && disk.files["/w/notes.txt"] == "three" && !session.isEdited)
    }

    @Test func aSaveThatFailsKeepsTheChanges() async {
        let disk = Disk()
        let session = editing("notes.txt", text: "one", on: disk)
        session.retype("changed")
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
        page.retype("# Two")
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
        json.retype("[]")
        #expect(!json.mustSaveToLook)

        // A picture written as text: the viewer shows the file itself, so changes are saved before looking.
        let data = DocumentSession(.viewing(path: "/w/drawing.svg", shownPath: "~/drawing.svg", text: "<svg/>", size: 6), tab: disk.tab)
        #expect(data.mode == .preview && data.canSwitch && data.lookingMode == .preview)
        await data.prepareToLook()
        #expect(data.local?.lastPathComponent == "drawing.svg" && disk.copies == 1)
        data.mode = .edit
        data.retype("<svg></svg>")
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

    @Test func aTableOfValues() async {
        let table = SeparatedValues.Table("name,qty,note\npear,5\napple,\"1,200\",ripe,extra\nfig,,\n", separator: ",")
        // The first row names the columns; a row with more values than names gets a column for them.
        #expect(table.header == ["name", "qty", "note", ""] && table.rows.count == 3)
        // A column is numbers when every value that is there is one.
        #expect(table.numeric == [false, true, false, false])
        #expect(table.caption == "3 rows · 4 columns")
        #expect(SeparatedValues.Table("a\n1", separator: ",").caption == "1 row · 1 column")
        // Nothing at all is an empty table, and reading away from the main thread gives the same.
        #expect(SeparatedValues.Table("", separator: ",") == SeparatedValues.Table())
        #expect(await SeparatedValues.Table.read("a\tb\n1\t2", separator: "\t") == SeparatedValues.Table("a\tb\n1\t2", separator: "\t"))
        #expect(SeparatedValues.Table.number(" 45% ") == 45 && SeparatedValues.Table.number("$3.50") == 3.5)
        #expect(SeparatedValues.Table.number("") == nil && SeparatedValues.Table.number("nan") == nil && SeparatedValues.Table.number("n/a") == nil)
    }

    @Test func sortingATable() {
        let table = SeparatedValues.Table("name,qty\nfile10,5\nFile2,\"1,200\"\nfile1,\npear,5\n", separator: ",")
        func names(_ column: Int, _ ascending: Bool) -> [String] { table.sorted(by: column, ascending: ascending).map { $0[0] } }
        // Text the way Finder orders names; numbers as numbers, a missing one before all others.
        #expect(names(0, true) == ["file1", "File2", "file10", "pear"] && names(0, false) == ["pear", "file10", "File2", "file1"])
        #expect(names(1, true).first == "file1" && names(1, true).last == "File2")
        #expect(names(1, false).first == "File2" && names(1, false).last == "file1")
        // Equal values are neither before nor after each other, whichever way it is sorted.
        #expect(Set(names(1, true)[1...2]) == ["file10", "pear"] && Set(names(1, false)[1...2]) == ["file10", "pear"])
        // The table itself keeps the order of the file; a column it doesn't have sorts nothing.
        #expect(table.rows.map { $0[0] } == ["file10", "File2", "file1", "pear"])
        #expect(table.sorted(by: 9, ascending: true).count == 4)
        // Numbers that are the same but written differently are neither before nor after each
        // other: they keep the order of the file, whichever way the column is sorted.
        let written = SeparatedValues.Table("n,id\n5,a\n5.0,b\n7,c\n5.00,d\n3,e\n05,f", separator: ",")
        #expect(written.sorted(by: 0, ascending: true).map { $0[1] } == ["e", "a", "b", "d", "f", "c"])
        #expect(written.sorted(by: 0, ascending: false).map { $0[1] } == ["c", "a", "b", "d", "f", "e"])
        // The same for text that orders the same.
        let same = SeparatedValues.Table("name,id\nb,1\na,2\nb,3\na,4", separator: ",")
        #expect(same.sorted(by: 0, ascending: true).map { $0[1] } == ["2", "4", "1", "3"])
        #expect(same.sorted(by: 0, ascending: false).map { $0[1] } == ["1", "3", "2", "4"])
        // Many equal values, sorted down: every 2 before every 1 before every 0.
        let many = SeparatedValues.Table("n\n" + (0..<500).map { String($0 % 3) }.joined(separator: "\n"), separator: ",")
        #expect(many.sorted(by: 0, ascending: false).map { $0[0] } == Array(repeating: "2", count: 166) + Array(repeating: "1", count: 167) + Array(repeating: "0", count: 167))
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
        session.retype("<svg></svg>")
        #expect(await session.save() && session.local == nil && disk.discarded == 1)
        session.mode = .preview
        await session.prepareToLook()
        #expect(disk.copies == 2)
        session.close()
        #expect(disk.discarded == 2 && disk.closed == 1)

        // A file that can't be brought over says so, and why.
        disk.failure = "gone"
        let lost = DocumentSession(.viewing(path: "/srv/a.png", shownPath: "/srv/a.png", text: nil, size: 9), tab: disk.tab)
        await lost.prepareToLook()
        #expect(lost.local == nil && lost.fetchFailed && lost.fetchProblem == "gone")
    }
}
