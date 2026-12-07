import AppKit
import Testing
@testable import Swiftty

/// Where the keyboard belongs in a pane, as its state says.
@Suite struct FocusTargetTests {
    private func target(file: Bool = false, browser: Bool = false, output: Bool = false, variables: Bool = false,
                        running: Bool = false, status: PaneModel.Status = .live) -> PaneModel.FocusTarget {
        PaneModel.focusTarget(fileOpen: file, browsingFiles: browser, viewingOutput: output, showingVariables: variables,
                              isRunning: running, status: status)
    }

    @Test func thePromptOrTheRunningProgram() {
        #expect(target() == .prompt)
        // The prompt can be typed into while the backend still reads the environment.
        #expect(target(status: .starting) == .prompt)
        #expect(target(running: true) == .terminal)
        // The ssh that connects runs in the tab, and may ask for a password.
        #expect(target(running: true, status: .connecting("Connecting…")) == .terminal)
    }

    @Test func nothingWhileThereIsNothingToTypeInto() {
        #expect(target(status: .connecting("Installing…")) == .none)
        #expect(target(status: .offer(.init(host: "box", system: "Linux x86_64", bytes: nil))) == .none)
        #expect(target(status: .failed("gone")) == .none)
    }

    @Test func whatIsOpenOverThePaneTopmostFirst() {
        #expect(target(variables: true) == .variables)
        #expect(target(output: true, variables: true) == .output)
        #expect(target(browser: true, output: true, variables: true) == .fileBrowser)
        #expect(target(file: true, browser: true, output: true, variables: true) == .document)
        // Also over a running program: the keys are the list's until it closes.
        #expect(target(variables: true, running: true) == .variables)
        #expect(target(file: true, running: true, status: .failed("gone")) == .document)
    }
}

/// A pane's terminal grid: what it starts with, and what fits the room it is given.
@MainActor @Suite struct GridTests {
    @Test func aTabHasATerminalSizeBeforeItIsEverLaidOut() {
        #expect(PaneModel.Grid.standard == PaneModel.Grid(columns: 80, rows: 24))
        // Nothing to go by yet: the grid stays as it is.
        #expect(PaneModel.grid(fitting: .zero, cell: CGSize(width: 8, height: 16), mode: .blocks) == nil)
        #expect(PaneModel.grid(fitting: CGSize(width: 800, height: 600), cell: .zero, mode: .blocks) == nil)
        #expect(PaneModel.grid(fitting: CGSize(width: 800, height: 0), cell: CGSize(width: 8, height: 16), mode: .blocks) == nil)
    }

    @Test func theGridThatFitsARoom() throws {
        let cell = CGSize(width: 8, height: 16)
        let blocks = try #require(PaneModel.grid(fitting: CGSize(width: 852, height: 520), cell: cell, mode: .blocks))
        // The output's inset on both sides, and the room a live block takes around its rows.
        #expect(blocks.columns == 100 && blocks.rows == 30)
        let full = try #require(PaneModel.grid(fitting: CGSize(width: 852, height: 520), cell: cell, mode: .terminal))
        #expect(full.columns == 100 && full.rows == 31)
        // Never smaller than a program can do something with.
        let tiny = try #require(PaneModel.grid(fitting: CGSize(width: 60, height: 30), cell: cell, mode: .blocks))
        #expect(tiny.columns == PaneModel.Grid.smallest.columns && tiny.rows == PaneModel.Grid.smallest.rows)
    }
}

/// The command line's controller, on a tab that answers from what the test says.
@MainActor @Suite struct PromptControllerTests {
    /// What a prompt asked of its tab.
    @MainActor final class Shell {
        var submitted: [(text: String, inShell: Bool)] = []
        /// Answers to lines that were submitted, still to be given.
        var waiting: [@MainActor (Bool) -> Void] = []
        var cleared = 0

        var tab: PromptController.Tab {
            PromptController.Tab(
                plan: { _, _ in ShellPlan() },
                submit: { text, way, done in
                    self.submitted.append((text, way == .inShell))
                    self.waiting.append(done)
                },
                shell: { ShellSnapshot(cwd: "/work", home: "/home/me", isLocal: true, lastExitCode: nil, environment: [:]) },
                files: { .local },
                engine: { CompletionEngine(specs: [CommandSpec("deploy", hints: [ArgumentHint("target")])]) },
                clear: { self.cleared += 1 })
        }

        func answer(_ accepted: Bool) { waiting.removeFirst()(accepted) }
    }

    private let shell = Shell()
    private let history = CommandHistory(loadShellHistory: false)

    private func prompt() -> (PromptController, PromptTextView) {
        let controller = PromptController(history: history, tab: shell.tab)
        let view = PromptTextView.make(on: controller)
        controller.view = view
        return (controller, view)
    }

    private func type(_ text: String, into view: PromptTextView) {
        view.insertText(text, replacementRange: view.selectedRange())
    }

    private let returnKey = #selector(NSResponder.insertNewline(_:))
    private let up = #selector(NSResponder.moveUp(_:))
    private let down = #selector(NSResponder.moveDown(_:))

    @Test func returnRunsTheLineOnce() {
        let (controller, view) = prompt()
        type("make test", into: view)
        #expect(controller.text == "make test" && controller.caretAtEnd)
        #expect(controller.perform(returnKey, in: view))
        // A second Return before the backend answered doesn't run it again.
        #expect(controller.perform(returnKey, in: view))
        #expect(shell.submitted.map(\.text) == ["make test"] && shell.submitted[0].inShell == false)
        // Taken: the line is empty, and there is no way back to it.
        shell.answer(true)
        #expect(controller.text.isEmpty && view.string.isEmpty && !controller.undo.canUndo)
    }

    @Test func aLineThatCannotRunStays() {
        let (controller, view) = prompt()
        type("nosuchprogram", into: view)
        #expect(controller.perform(returnKey, in: view))
        shell.answer(false)
        #expect(controller.text == "nosuchprogram")
        // It can be tried again, in the shell this time (⌘Return, Shell › Run in zsh).
        controller.submit(inShell: true)
        #expect(shell.submitted.count == 2 && shell.submitted[1].inShell && shell.submitted[1].text == "nosuchprogram")
        // What was typed while the backend was answering isn't thrown away with the line that ran.
        type(" --more", into: view)
        shell.answer(true)
        #expect(controller.text == "nosuchprogram --more")
    }

    @Test func shiftReturnIsLeftToTheTextView() {
        let (controller, view) = prompt()
        type("echo one", into: view)
        // A second line, which is what a text view does with it by itself: nothing is run.
        #expect(!controller.perform(returnKey, in: view, shift: true))
        #expect(shell.submitted.isEmpty)
        // ⌃Return's command is a line break as well, and not the separator a text view would put in.
        #expect(controller.perform(#selector(NSResponder.insertLineBreak(_:)), in: view))
        #expect(controller.text == "echo one\n" && shell.submitted.isEmpty)
    }

    @Test func upAndDownBrowseTheHistory() {
        history.add("first")
        history.add("second")
        let (controller, view) = prompt()
        type("dra", into: view)
        #expect(controller.perform(up, in: view) && controller.text == "second")
        #expect(controller.perform(up, in: view) && controller.text == "first")
        // At the oldest it stays.
        #expect(controller.perform(up, in: view) && controller.text == "first")
        #expect(controller.perform(down, in: view) && controller.text == "second")
        // Past the newest: what was being typed is back.
        #expect(controller.perform(down, in: view) && controller.text == "dra" && controller.caretAtEnd)
        // With nothing brought up, ↓ is the text view's (it moves the caret).
        #expect(!controller.perform(down, in: view))
    }

    @Test func olderCommandsAreListedWhileGoingThroughThem() {
        history.add("first")
        history.add("second\nline")
        let (controller, view) = prompt()
        let escape = #selector(NSResponder.cancelOperation(_:))
        type("dra", into: view)
        // ↑ lists every command, oldest first, with the one on the line highlighted.
        #expect(controller.perform(up, in: view) && controller.isShowingCompletions && controller.listing == .history)
        #expect(controller.items.map(\.display) == ["first", "second ↵ line"] && controller.selection == 1)
        view.setSelectedRange(NSRange(location: 0, length: 0))
        #expect(controller.perform(up, in: view) && controller.selection == 0 && controller.text == "first")
        // Escape: the list goes, and what was being typed is back.
        #expect(controller.perform(escape, in: view) && !controller.isShowingCompletions && controller.text == "dra")
        // A click on a row puts its command on the line; ↑ goes on from there.
        #expect(controller.perform(up, in: view))
        controller.pick(1)
        #expect(controller.text == "second\nline" && !controller.isShowingCompletions)
        view.setSelectedRange(NSRange(location: 0, length: 0))
        #expect(controller.perform(up, in: view) && controller.text == "first")
        // Typing makes the line the person's own: the list goes.
        type(" --flag", into: view)
        #expect(!controller.isShowingCompletions && controller.listing == .completions)
        // Return runs the command on the line, whatever is highlighted.
        #expect(controller.perform(up, in: view) && controller.perform(returnKey, in: view))
        #expect(shell.submitted.map(\.text) == ["second\nline"] && !controller.isShowingCompletions)
    }

    @Test func anOlderCommandsArgumentsAreNotHintedAtUntilItIsEdited() {
        history.add("deploy ")
        let (controller, view) = prompt()
        type("deploy ", into: view)
        #expect(controller.argumentHelp?.placeholder == "‹target›")
        // Going through older commands: the list is what is read, no hint is shown with it.
        view.insertText("", replacementRange: NSRange(location: 0, length: 7))
        #expect(controller.perform(up, in: view) && controller.text == "deploy " && controller.argumentHelp == nil)
        // Moving the caret in it isn't editing it.
        view.setSelectedRange(NSRange(location: 6, length: 0))
        #expect(controller.argumentHelp == nil)
        // Editing it is: the hint is back.
        view.setSelectedRange(NSRange(location: 7, length: 0))
        type("s", into: view)
        #expect(controller.argumentHelp?.placeholder == "‹target›")
        // And so is the line the person had, once ↓ or Escape brings it back.
        view.insertText("", replacementRange: NSRange(location: 7, length: 1))
        #expect(controller.perform(up, in: view) && controller.argumentHelp == nil)
        #expect(controller.perform(down, in: view) && controller.text == "deploy " && controller.argumentHelp != nil)
    }

    @Test func typingMakesABrowsedLineThePersonsOwn() {
        history.add("first")
        history.add("second")
        let (controller, view) = prompt()
        #expect(controller.perform(up, in: view) && controller.text == "second")
        type(" --flag", into: view)
        // ↓ doesn't throw the edit away for the draft; ↑ starts from the newest again.
        #expect(!controller.perform(down, in: view) && controller.text == "second --flag")
        #expect(controller.perform(up, in: view) && controller.text == "second")
    }

    @Test func arrowsInTheMiddleOfSeveralLinesMoveTheCaret() {
        history.add("first")
        let (controller, view) = prompt()
        type("one\ntwo", into: view)
        // On the last line of two: ↑ goes up a line, it doesn't bring up an older command.
        #expect(!controller.perform(up, in: view) && controller.text == "one\ntwo")
        view.setSelectedRange(NSRange(location: 1, length: 0))
        #expect(controller.perform(up, in: view) && controller.text == "first")
    }

    @Test func rightTakesTheGreySuggestion() {
        history.add("git status --short")
        let (controller, view) = prompt()
        type("git st", into: view)
        #expect(controller.suggestion == "atus --short")
        #expect(controller.perform(#selector(NSResponder.moveRight(_:)), in: view))
        #expect(controller.text == "git status --short" && controller.suggestion == nil)
        // Taking it is an edit like typing: it can be undone.
        #expect(controller.undo.canUndo)
        // Not at the end of the line: → only moves.
        view.setSelectedRange(NSRange(location: 2, length: 0))
        #expect(!controller.perform(#selector(NSResponder.moveRight(_:)), in: view))
    }

    @Test func escapeDismissesWhatIsThePromptsAndIsPassedOnOtherwise() {
        history.add("git status")
        let (controller, view) = prompt()
        let escape = #selector(NSResponder.cancelOperation(_:))
        type("git", into: view)
        #expect(controller.suggestion == " status")
        #expect(controller.perform(escape, in: view) && controller.suggestion == nil)
        // Nothing left to dismiss: the key isn't the prompt's (a Done button may want it).
        #expect(!controller.perform(escape, in: view))
    }

    @Test func controlKeysEmptyTheLineAndClearTheBlocks() {
        let (controller, view) = prompt()
        type("half a line", into: view)
        // As typing would: it is an edit of the text view's, which ⌘Z takes back.
        #expect(controller.perform(controlKey: "u", in: view) && controller.text.isEmpty && controller.undo.canUndo)
        type("another", into: view)
        #expect(controller.perform(controlKey: "c", in: view) && controller.text.isEmpty)
        #expect(controller.perform(controlKey: "l", in: view) && shell.cleared == 1)
        #expect(!controller.perform(controlKey: "a", in: view))
    }

    @Test func theTextOutlastsTheView() {
        let (controller, view) = prompt()
        type("echo half", into: view)
        view.setSelectedRange(NSRange(location: 4, length: 0))
        // The tab is switched away from: its view goes. And back: another view, on the same text.
        view.detach()
        let again = PromptTextView.make(on: controller)
        controller.view = again
        #expect(again.string == "echo half" && again.selectedRange() == NSRange(location: 4, length: 0))
        #expect(controller.storage.layoutManagers.count == 1)
        // The way back from what was typed before is still there.
        controller.undo.undo()
        #expect(controller.text.isEmpty && again.string.isEmpty)
    }

    @Test func textPutThereFromOutsideIsNotTyping() {
        let (controller, view) = prompt()
        type("old", into: view)
        // (What the variables list or a plugin does.)
        controller.setText("export NAME='value'")
        #expect(view.string == "export NAME='value'" && controller.caretAtEnd && !controller.undo.canUndo)
        // The text view has it in the prompt's type.
        #expect(controller.storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont == PromptTextView.font)
    }

    @Test func textPutThereFromOutsideEndsTheWayThroughOlderCommands() {
        history.add("first")
        let (controller, view) = prompt()
        type("dra", into: view)
        #expect(controller.perform(up, in: view) && controller.text == "first")
        controller.setText("export NAME='value'")
        // ↓ is the text view's again: it doesn't bring back what was typed before ↑.
        #expect(!controller.perform(down, in: view) && controller.text == "export NAME='value'")
    }

    @Test func insertingWithNoViewGoesAtTheEnd() {
        let (controller, view) = prompt()
        type("git ", into: view)
        // The tab is switched away from: its view goes, and isn't typed into after.
        view.detach()
        #expect(controller.view == nil)
        controller.insert("status")
        #expect(controller.text == "git status")
    }

    @Test func aViewThatIsNotTheControllersLeavesTheKeysAlone() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let content = try #require(window.contentView)
        let (controller, old) = prompt()
        // A quick command: the next prompt is there before the last one has gone.
        let next = PromptTextView.make(on: controller)
        controller.view = next
        content.addSubview(old)
        content.addSubview(next)
        next.isKeyboardTarget = true
        old.isKeyboardTarget = true
        #expect(window.firstResponder === next)
    }

    @Test func thePromptIsAsTallAsItsText() throws {
        let (controller, view) = prompt()
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 300, height: 20))
        scroll.documentView = view
        let one = view.height(forWidth: 300)
        controller.setText("for f in *\ndo")
        let two = view.height(forWidth: 300)
        #expect(two > one)
        // Also for text that wasn't typed (↑ bringing up a command of several lines).
        controller.setText("for f in *\ndo\necho $f\ndone")
        #expect(view.height(forWidth: 300) > two)
        controller.setText("")
        #expect(view.height(forWidth: 300) == one)
        // A line too long for the width wraps.
        controller.setText(String(repeating: "word ", count: 40))
        #expect(view.height(forWidth: 300) > one)
    }
}

/// Taking the keyboard: the rule every view of a pane takes it by.
@MainActor @Suite struct KeyboardTests {
    /// A view that can have the keys.
    final class Holder: NSView {
        override var acceptsFirstResponder: Bool { true }
    }

    @Test func aViewWhoseTurnItIsTakesTheKeys() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let content = try #require(window.contentView)
        let field = NSTextField(string: "find")
        let holder = Holder()
        for view in [field, holder] {
            view.frame = NSRect(x: 0, y: 0, width: 100, height: 22)
            content.addSubview(view)
        }
        holder.takeKeyboard()
        #expect(window.firstResponder === holder)
        // Also from a field that is being edited (the find bar of something that is closing):
        // whether a field may keep the keys is said by the keyboard target, not found out here.
        #expect(window.makeFirstResponder(field))
        holder.takeKeyboard()
        #expect(window.firstResponder === holder)
        // A view that is in no window takes nothing.
        Holder().takeKeyboard()
        #expect(window.firstResponder === holder)
    }
}
