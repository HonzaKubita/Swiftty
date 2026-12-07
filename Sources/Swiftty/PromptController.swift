import AppKit
import Observation

/// One pane's command line: its text and the way back from what was typed, the list above
/// it (completions, or the older commands ↑ goes through), the grey suggestion.
///
/// The pane owns it, so all of that outlasts the views: a tab that is switched away from
/// and back shows its line as it was left. The text view is built around `storage` and
/// undoes with `undo`, as the editor's is around its session's.
@MainActor
@Observable
final class PromptController: NSObject {
    /// What the prompt needs of the tab it belongs to.
    struct Tab {
        /// How a line would run. `cycle`: first move on to the next thing its name means (⌥Tab).
        var plan: @MainActor (_ text: String, _ cycle: Bool) async -> ShellPlan
        /// Run a line. `done` hears false when it stays in the prompt (it can't run as it is).
        var submit: @MainActor (_ text: String, _ way: LineRun, _ done: @escaping @MainActor (Bool) -> Void) -> Void
        /// The shell's state and its machine's files, for completion.
        var shell: @MainActor () -> ShellSnapshot
        var files: @MainActor () -> HostFiles
        /// What completes commands and knows their arguments (the enabled plugins' engine).
        var engine: @MainActor () -> CompletionEngine
        /// ⌃L: remove the finished blocks.
        var clear: @MainActor () -> Void = {}
    }

    /// How the line is coloured: the parts the backend found in it, and how its command will run.
    struct Coloring: Equatable {
        var spans: [ShellPlan.Span] = []
        var action = "empty"
        /// Which of the backend's answers this is. Every answer colours the line afresh,
        /// also one that says the same as the last (the text was typed again meanwhile).
        var answer = 0
    }

    /// What the list above the line holds.
    enum Listing {
        /// What the word at the caret can be completed to.
        case completions
        /// The commands that were run, oldest first, the one ↑ has got to highlighted.
        case history
    }

    private(set) var items: [Completion] = []
    /// The highlighted row. Of completions none is until Tab (or ↓) picks one; of older
    /// commands it is the one on the line.
    var selection: Int?
    private(set) var isShowingCompletions = false
    private(set) var listing = Listing.completions
    private(set) var suggestion: String?
    /// Where in the prompt view the list starts: at the caret for completions, at the
    /// line's start for older commands.
    private(set) var caretX: CGFloat = 0
    /// How the typed line will run (which program, a builtin, zsh, or not at all).
    private(set) var plan = ShellPlan()
    private(set) var coloring = Coloring()
    /// What the command expects where the caret is, from the plugins' argument hints.
    private(set) var argumentHelp: CompletionEngine.ArgumentHelp?

    /// The line's text: the text view writes straight into it.
    @ObservationIgnored let storage = NSTextStorage()
    /// The way back from what was typed. The prompt's own, so it lasts as long as the text does.
    @ObservationIgnored let undo = UndoManager()
    /// Where the caret (or the selection) is: kept for a view that is made later.
    @ObservationIgnored private(set) var selectedRange = NSRange(location: 0, length: 0)
    /// The view the line is shown in, while there is one. Typing reaches the controller as
    /// the view's delegate; this is for the edits that go the other way (a completion that
    /// is put in, the caret after an older command is brought up).
    @ObservationIgnored weak var view: PromptTextView?

    @ObservationIgnored private let history: CommandHistory
    @ObservationIgnored private let tab: Tab
    @ObservationIgnored private var tokenRange = NSRange(location: 0, length: 0)
    @ObservationIgnored private var completionTask: Task<Void, Never>?
    @ObservationIgnored private var planTask: Task<Void, Never>?
    /// Where ↑ has got to in the history; nil while the line is the person's own.
    @ObservationIgnored private var historyIndex: Int?
    /// What was on the line before ↑ replaced it: ↓ past the newest command brings it back.
    @ObservationIgnored private var historyDraft: String?
    /// Escape hides the list until the next edit.
    @ObservationIgnored private var dismissedByUser = false
    /// True between Return and the backend's answer, so a second Return doesn't run it twice.
    @ObservationIgnored private var submitting = false

    init(history: CommandHistory, tab: Tab) {
        self.history = history
        self.tab = tab
        super.init()
        storage.delegate = self
    }

    // MARK: The text

    /// How the line's text is set (the view types with the same).
    static let attributes: [NSAttributedString.Key: Any] = [.font: PromptTextView.font, .foregroundColor: NSColor.labelColor]

    var text: String {
        access(keyPath: \.text)
        return storage.string
    }

    var caret: Int { selectedRange.location }
    var caretAtEnd: Bool { selectedRange.length == 0 && caret == storage.length }
    private var isOnFirstLine: Bool { !storage.mutableString.substring(to: min(caret, storage.length)).contains("\n") }
    private var isOnLastLine: Bool { !storage.mutableString.substring(from: min(caret, storage.length)).contains("\n") }

    /// Put other text on the line from outside the keyboard: an older command, nothing once
    /// a line ran, what a plugin or the variables list wrote. The caret goes to its end.
    /// It isn't typing: no list of completions comes up, and the way back from what was
    /// typed before ends here (it would lead to a text that is gone). So does going
    /// through older commands: ↓ doesn't bring back a line from before this one.
    func setText(_ text: String) {
        historyIndex = nil
        historyDraft = nil
        replaceText(text)
    }

    /// The line is replaced, whoever does it (see `setText`; ↑ and ↓ put a command here).
    private func replaceText(_ text: String) {
        undo.removeAllActions()
        storage.setAttributedString(NSAttributedString(string: text, attributes: Self.attributes))
        selectedRange = NSRange(location: storage.length, length: 0)
        view?.setSelectedRange(selectedRange)
        dismiss()
        lineChanged()
    }

    /// Put text into the line where the caret is, as if it was typed (what a plugin's
    /// `insert` does). With no view to type it into, it goes at the end.
    func insert(_ text: String) {
        if let view {
            view.insertText(text, replacementRange: view.selectedRange())
        } else {
            setText(storage.string + text)
        }
    }

    /// The text or the caret is another: what is shown about the line follows.
    private func lineChanged() {
        let text = storage.string
        let suggested = caretAtEnd ? history.suggestion(for: text).map { String($0.dropFirst(text.count)) } : nil
        if suggested != suggestion { suggestion = suggested }
        refreshPlan()
        refreshArgumentHelp()
    }

    /// The caret moved (or the text changed): the hint follows it.
    private func refreshArgumentHelp() {
        // Not for a command ↑ brought up, until it is edited: the list of older commands
        // is what is being read then.
        let help = historyIndex == nil ? tab.engine().argumentHelp(text: storage.string, caret: caret) : nil
        if help != argumentHelp { argumentHelp = help }
    }

    /// Ask the backend again how the line will run. Called when the text changes and when
    /// the shell does (another folder can hold another `./script`).
    /// - Parameter cycle: ⌥Tab: when the command's name means several things, use the next one.
    func refreshPlan(cycle: Bool = false) {
        let text = storage.string
        // An answer still on its way is for a text that has moved on: it is dropped.
        planTask?.cancel()
        planTask = Task { [weak self, tab] in
            let plan = await tab.plan(text, cycle)
            guard let self, !Task.isCancelled else { return }
            if plan != self.plan { self.plan = plan }
            self.coloring = Coloring(spans: plan.spans, action: plan.action, answer: self.coloring.answer + 1)
        }
    }

    // MARK: Running the line

    /// Return, or ⌘Return and Shell › Run in zsh (`inShell`): run what is on the line.
    func submit(inShell: Bool) {
        submit(inShell ? .inShell : .planned)
    }

    private func submit(_ way: LineRun) {
        let text = storage.string
        dismiss()
        guard !submitting else { return }
        submitting = true
        tab.submit(text, way) { [weak self] accepted in
            guard let self else { return }
            self.submitting = false
            // A line that can't run (no such program, an open quote) stays, for fixing or ⌘Return.
            guard accepted else { return }
            self.historyIndex = nil
            self.historyDraft = nil
            // (Unless something else was typed while the backend was answering.)
            if self.storage.string == text { self.setText("") }
        }
    }

    // MARK: Keys

    /// A key the text system names a command for (Return is `insertNewline:`, ↑ is
    /// `moveUp:`…), so the person's own key bindings count, and an input method that is
    /// composing gets its keys first. True when the prompt did something with it; false
    /// leaves it to the text view.
    /// - Parameter shift: ⇧ is held (⇧Return has no command of its own: it is a line break,
    ///   or, on `ssh host`, runs the ssh program in this tab).
    func perform(_ command: Selector, in view: NSTextView, shift: Bool = false) -> Bool {
        switch command {
        case #selector(NSResponder.insertNewline(_:)):
            if shift {
                // ⇧Return on `ssh host`: the ssh program, here, and not a tab on that host.
                if plan.offersProgram {
                    submit(.asProgram)
                    return true
                }
                // Otherwise a second line, which is what a text view does with it by itself.
                return false
            }
            // Return uses the picked completion; with nothing picked it runs the command.
            if !completionKey(.accept) { submit(inShell: false) }
            return true
        case #selector(NSResponder.insertLineBreak(_:)):
            // ⌃Return: a second line too (not the line separator a text view would put in).
            view.insertNewlineIgnoringFieldEditor(nil)
            return true
        case #selector(NSResponder.insertTab(_:)):
            return completionKey(.tab)
        case #selector(NSResponder.insertBacktab(_:)):
            return completionKey(.backtab)
        case #selector(NSResponder.insertTabIgnoringFieldEditor(_:)):
            // ⌥Tab.
            refreshPlan(cycle: true)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            if completionKey(.dismiss) { return true }
            guard suggestion != nil else { return false }
            suggestion = nil
            return true
        case #selector(NSResponder.moveUp(_:)):
            if completionKey(.up) { return true }
            guard isOnFirstLine, let older = olderCommand() else { return false }
            if historyDraft == nil { historyDraft = storage.string }
            browse(to: older)
            return true
        case #selector(NSResponder.moveDown(_:)):
            if completionKey(.down) { return true }
            guard isOnLastLine, let draft = historyDraft else { return false }
            if let newer = newerCommand() {
                browse(to: newer)
            } else {
                setText(draft)
            }
            return true
        case #selector(NSResponder.moveRight(_:)):
            // → at the end of the line takes the grey suggestion.
            guard caretAtEnd, let suggested = suggestion, !suggested.isEmpty else { return false }
            view.insertText(suggested, replacementRange: selectedRange)
            suggestion = nil
            return true
        default:
            return false
        }
    }

    /// ⌃C, ⌃U and ⌃L, which the text system has no command for. True when the key was one of them.
    func perform(controlKey character: String, in view: NSTextView) -> Bool {
        switch character {
        case "c", "u":
            // Empty the line, as typing would: ⌘Z brings it back.
            view.insertText("", replacementRange: NSRange(location: 0, length: storage.length))
            return true
        case "l":
            tab.clear()
            return true
        default:
            return false
        }
    }

    enum CompletionKey { case tab, backtab, up, down, accept, dismiss }

    /// A key the completion list may have a use for. True when it did.
    private func completionKey(_ key: CompletionKey) -> Bool {
        if listing == .history, isShowingCompletions {
            switch key {
            case .up, .down, .accept:
                // ↑ and ↓ go on through the commands, and Return runs the one on the line.
                return false
            case .tab:
                // The command on the line is completed as a typed one would be.
                dismiss()
            case .backtab:
                return true
            case .dismiss:
                // Back to what was on the line before ↑.
                setText(historyDraft ?? "")
                return true
            }
        }
        switch key {
        case .tab:
            if isShowingCompletions, !items.isEmpty {
                selection = selection.map { ($0 + 1) % items.count } ?? 0
            } else {
                refreshCompletions(selectFirst: true)
            }
            return true
        case .backtab:
            guard isShowingCompletions, !items.isEmpty else { return true }
            selection = selection.map { ($0 - 1 + items.count) % items.count } ?? items.count - 1
            return true
        case .down:
            guard isShowingCompletions, !items.isEmpty else { return false }
            selection = selection.map { ($0 + 1) % items.count } ?? 0
            return true
        case .up:
            // With nothing picked, ↑ browses history as usual.
            guard isShowingCompletions, !items.isEmpty, let picked = selection else { return false }
            selection = picked == 0 ? nil : picked - 1
            return true
        case .accept:
            guard isShowingCompletions, let picked = selection, items.indices.contains(picked) else { return false }
            apply(items[picked])
            return true
        case .dismiss:
            guard isShowingCompletions else { return false }
            dismiss()
            dismissedByUser = true
            return true
        }
    }

    // MARK: History

    /// The command before the one ↑ last brought up; the oldest again once there is none.
    private func olderCommand() -> String? {
        let entries = history.entries
        guard !entries.isEmpty else { return nil }
        let index = (historyIndex ?? entries.count) - 1
        guard index >= 0 else { return entries.first }
        historyIndex = index
        return entries[index]
    }

    /// The command after the one that is up; nil past the newest (the person's own line is next).
    private func newerCommand() -> String? {
        let entries = history.entries
        guard let current = historyIndex, current + 1 < entries.count else {
            historyIndex = nil
            return nil
        }
        historyIndex = current + 1
        return entries[current + 1]
    }

    /// Put the command ↑ or ↓ got to on the line, and list it among the others: the list
    /// is the one completions come up in, with the commands in the order they were run,
    /// so the newest is nearest the line and ↑ goes up through them.
    private func browse(to command: String) {
        replaceText(command)
        items = history.entries.map {
            Completion(display: $0.replacingOccurrences(of: "\n", with: " ↵ "), replacement: $0,
                       kind: .symbol("clock.arrow.circlepath"))
        }
        selection = historyIndex
        caretX = 0
        listing = .history
        isShowingCompletions = true
    }

    // MARK: Completions

    func refreshCompletions(selectFirst: Bool = false) {
        guard !dismissedByUser || selectFirst else { return }
        let text = storage.string, caret = caret
        let shell = tab.shell()
        let host = tab.files()
        let engine = tab.engine()
        let recent = history.recentCommandNames()
        completionTask?.cancel()
        completionTask = Task { [weak self] in
            let result = await engine.completions(text: text, caret: caret, shell: shell, host: host,
                                                  recentCommands: recent)
            guard let self, !Task.isCancelled else { return }
            // The text moved on while we were listing: list again for what's there now,
            // rather than leaving the old list on screen.
            guard self.storage.string == text, self.caret == caret else {
                self.refreshCompletions(selectFirst: selectFirst)
                return
            }
            self.tokenRange = result.range
            self.listing = .completions
            self.items = result.items
            self.selection = selectFirst && !result.items.isEmpty ? 0 : nil
            self.caretX = self.view?.caretRect.minX ?? 0
            self.isShowingCompletions = !result.items.isEmpty
        }
    }

    /// Put a completion in place of the word it completes: an edit like any typed one, so
    /// ⌘Z takes it back, and what comes next (a folder's contents, a command's arguments)
    /// is listed as after typing it.
    func apply(_ item: Completion) {
        guard let view else { return }
        // Nothing stays highlighted from the old list while the new one loads.
        selection = nil
        let length = storage.length
        let start = min(tokenRange.location, length)
        let range = NSRange(location: start, length: min(tokenRange.length, length - start))
        guard view.shouldChangeText(in: range, replacementString: item.replacement) else { return }
        view.replaceCharacters(in: range, with: item.replacement)
        let inserted = (item.replacement as NSString).length
        view.setSelectedRange(NSRange(location: start + inserted, length: 0))
        // (Until the next list is in, another pick from this one replaces what was just put in.)
        tokenRange = NSRange(location: start, length: inserted)
        view.didChangeText()
    }

    /// A click on a row: the completion is put in; the older command is put on the line.
    func pick(_ index: Int) {
        guard items.indices.contains(index) else { return }
        switch listing {
        case .completions:
            apply(items[index])
        case .history:
            // ↑ and ↓ go on from it.
            historyIndex = index
            replaceText(items[index].replacement)
        }
    }

    func dismiss() {
        completionTask?.cancel()
        isShowingCompletions = false
        listing = .completions
        items = []
        selection = nil
    }
}

extension PromptController: @MainActor NSTextStorageDelegate {
    func textStorage(_ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions,
                     range editedRange: NSRange, changeInLength delta: Int) {
        guard editedMask.contains(.editedCharacters) else { return }
        // (The storage isn't a property the controller sets, so whoever reads `text` is told here.)
        withMutation(keyPath: \.text) {}
        view?.textChanged()
    }
}

extension PromptController: @MainActor NSTextViewDelegate {
    // (Without this the text view would use the window's undo, which the editor's file may be using.)
    func undoManager(for view: NSTextView) -> UndoManager? { undo }

    func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        perform(commandSelector, in: textView, shift: (textView as? PromptTextView)?.shiftHeld == true)
    }

    /// Something was typed (or pasted, undone, completed).
    func textDidChange(_ notification: Notification) {
        guard let view = notification.object as? NSTextView else { return }
        selectedRange = view.selectedRange()
        // The line is the person's own again, whatever ↑ had brought up.
        historyIndex = nil
        historyDraft = nil
        dismissedByUser = false
        if listing == .history { dismiss() }
        lineChanged()
        // Arguments complete as you type (after "cd " the folders show up); the command
        // name itself only when the list is already open.
        let beforeCaret = storage.mutableString.substring(to: min(caret, storage.length))
        if beforeCaret.contains(" ") || isShowingCompletions {
            refreshCompletions()
        } else {
            dismiss()
        }
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        guard let view = notification.object as? NSTextView else { return }
        selectedRange = view.selectedRange()
        refreshArgumentHelp()
    }
}
