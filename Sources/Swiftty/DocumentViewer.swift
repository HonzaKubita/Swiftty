import AppKit
import AVKit
import Quartz
import SwiftUI
import UniformTypeIdentifiers

/// A file opened in the pane by Swiftty's own `edit` or `view` command. The file is on the
/// tab's machine; it is read and saved through the tab's backend, so both commands work
/// the same on a server.
struct OpenDocument: Identifiable, Equatable {
    enum Mode: Equatable {
        case edit       // the text editor
        case markdown   // a Markdown file as a formatted page
        case text       // any other text, to read: the same plain type as the editor's
        case table      // comma- or tab-separated values, as a table
        case preview    // anything else, the way Quick Look shows it: an image, a film, a PDF…
    }

    let id = UUID()
    /// The file's absolute path on the tab's machine.
    var path: String
    /// The path as people read it ("~/notes.md").
    var shownPath: String
    /// The file's text as it is on disk, when it is text (and not too large to hand over).
    var text: String?
    /// The file isn't there yet: saving makes it.
    var isNew = false
    /// Its size in bytes.
    var size: Int64 = 0
    /// How it opens.
    var mode: Mode

    var name: String { (path as NSString).lastPathComponent }
    private var kind: String { (path as NSString).pathExtension.lowercased() }
    var isMarkdown: Bool { ["md", "markdown", "mdown", "mkd"].contains(kind) }
    /// What separates a table file's values; nil for a file that isn't one.
    var separator: Character? { ["csv": ",", "tsv": "\t", "tab": "\t"][kind] }

    /// How the file is looked at (as opposed to edited): Markdown as a page, values as a
    /// table, other text as text; and what isn't text, or is text that draws something (an
    /// SVG picture, a web page, rich text), the way Quick Look shows it.
    var lookingMode: Mode {
        guard text != nil else { return .preview }
        if isMarkdown { return .markdown }
        if separator != nil { return .table }
        if let type = UTType(filenameExtension: kind), type.conforms(to: .image) || type.conforms(to: .html) || type.conforms(to: .rtf) {
            return .preview
        }
        return .text
    }

    /// The file as `view` opens it.
    static func viewing(path: String, shownPath: String, text: String?, size: Int64) -> OpenDocument {
        var document = OpenDocument(path: path, shownPath: shownPath, text: text, size: size, mode: .preview)
        document.mode = document.lookingMode
        return document
    }
}

/// A file while it is open in the editor or the viewer: what was typed, whether it is
/// saved, how it is being looked at.
@MainActor
@Observable
final class DocumentSession: NSObject, Identifiable {
    /// What the session needs of the tab the file belongs to.
    struct Tab {
        /// Save a text file on the tab's machine; returns what went wrong, if anything.
        var write: @MainActor (_ text: String, _ path: String) async -> String?
        /// Where the viewer can read the file from (a copy, for a file on a server). Throws
        /// when it couldn't be brought over; the error says why.
        var localFile: @MainActor (_ document: OpenDocument, _ progress: @escaping @MainActor (Double) -> Void) async throws -> URL
        /// The copy isn't needed any more.
        var discardCopy: @MainActor (_ document: OpenDocument) -> Void = { _ in }
        /// The session is over: take the viewer away.
        var close: @MainActor () -> Void = {}
        /// The file is on another machine, and what that machine is called.
        var isRemote = false
        var machineName = "this Mac"
    }

    let document: OpenDocument
    @ObservationIgnored private let tab: Tab

    /// The text as it is in the editor: the editor's text view writes straight into it,
    /// so nothing is copied while typing.
    @ObservationIgnored let storage: NSTextStorage
    /// The way back from what was typed. The session's own, as the text is: it lasts from
    /// Edit to View and back, and the window's undo (the prompt's) never holds a change to
    /// a text that may be gone.
    @ObservationIgnored let undo = UndoManager()
    /// The text as it is in the file, and how long it is (in the storage's units).
    @ObservationIgnored private var saved: String
    @ObservationIgnored private var savedLength: Int
    /// The text isn't what is in the file.
    private(set) var isEdited = false
    var mode: OpenDocument.Mode
    private(set) var isNew: Bool
    private(set) var problem: String?
    private(set) var saving = false
    /// The person asked to close with changes that aren't saved: they are being asked what to do.
    var askingToClose = false
    /// The file where the viewer can read it: itself on this Mac, a copy when it is on a server.
    private(set) var local: URL?
    /// How much of a server's file has come over, 0 to 1.
    private(set) var fetched = 0.0
    /// Why the file couldn't be brought over, when it couldn't.
    private(set) var fetchProblem: String?
    var fetchFailed: Bool { fetchProblem != nil }

    nonisolated var id: UUID { document.id }
    var isRemote: Bool { tab.isRemote }
    var machineName: String { tab.machineName }

    init(_ document: OpenDocument, tab: Tab) {
        self.document = document
        self.tab = tab
        saved = document.text ?? ""
        savedLength = (saved as NSString).length
        storage = NSTextStorage(string: saved)
        mode = document.mode
        isNew = document.isNew
        super.init()
        storage.delegate = self
    }

    /// The text as a string: for saving it and for looking at it (the editor works on `storage`).
    var text: String {
        access(keyPath: \.text)
        return storage.string
    }

    /// Is the text what is in the file? Nearly always its length says no; only when that
    /// is the same are the two compared.
    private func compareWithSaved() {
        let edited = storage.length != savedLength || !storage.mutableString.isEqual(to: saved)
        if edited != isEdited { isEdited = edited }
    }

    /// How the file is looked at (as opposed to edited).
    var lookingMode: OpenDocument.Mode { document.lookingMode }
    /// A text file can be looked at while it is written. (Not one opened as new by `edit`,
    /// unless it is Markdown; and one that isn't text has nothing to switch to.)
    var canSwitch: Bool { document.text != nil && (document.isMarkdown || document.mode != .edit) }
    /// The viewer shows the file as it is saved: changes have to be saved before switching to it.
    var mustSaveToLook: Bool { mode == .edit && isEdited && lookingMode == .preview }
    /// There is something to save: changes (also while a Markdown file is looked at as a
    /// page), or a new file that isn't on disk yet.
    var canSave: Bool { !saving && (isEdited || (isNew && mode == .edit)) }

    @discardableResult
    func save() async -> Bool {
        guard !saving else { return false }
        saving = true
        defer { saving = false }
        let writing = text
        if let failure = await tab.write(writing, document.path) {
            problem = failure
            return false
        }
        saved = writing
        savedLength = (writing as NSString).length
        // (What was typed while it was being written is still to be saved.)
        compareWithSaved()
        isNew = false
        problem = nil
        // A copy that was brought over for the viewer is old now.
        if tab.isRemote {
            tab.discardCopy(document)
            local = nil
        }
        return true
    }

    /// Bring the file to where the viewer can read it, once it is looked at that way.
    func prepareToLook() async {
        guard mode == .preview, local == nil else { return }
        fetchProblem = nil
        fetched = 0
        do {
            let file = try await tab.localFile(document) { [weak self] in self?.fetched = $0 }
            // (Called off meanwhile: the file is looked at another way by now, or not at all.)
            guard !Task.isCancelled else { return }
            local = file
        } catch {
            guard !Task.isCancelled, !(error is CancellationError) else { return }
            fetchProblem = error.localizedDescription
        }
    }

    /// Escape or Done: close, asking first when there are changes that aren't saved.
    func requestClose() {
        if isEdited { askingToClose = true } else { close() }
    }

    func close() {
        askingToClose = false
        // (The way back ends with the session: nothing is left pointing at its text.)
        undo.removeAllActions()
        tab.discardCopy(document)
        tab.close()
    }
}

extension DocumentSession: @MainActor NSTextStorageDelegate {
    /// The text changed: typed, undone, replaced from the find bar.
    func textStorage(_ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions,
                     range editedRange: NSRange, changeInLength delta: Int) {
        guard editedMask.contains(.editedCharacters) else { return }
        // (The storage isn't a property the session sets, so whoever reads `text` is told here.)
        withMutation(keyPath: \.text) {}
        compareWithSaved()
    }
}

/// The editor and the viewer, over the pane.
struct DocumentViewer: View {
    @Bindable var session: DocumentSession

    private var document: OpenDocument { session.document }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            switch session.mode {
            case .edit:
                EditorText(storage: session.storage, undo: session.undo, onCancel: { session.requestClose() })
            case .text:
                EditorText(storage: session.storage, undo: session.undo, isEditable: false, onCancel: { session.requestClose() })
            case .markdown:
                MarkdownPage(text: session.text)
                    .modifier(TakesKeys())
            case .table:
                ValuesTable(text: session.text, separator: document.separator ?? ",")
            case .preview:
                preview
            }
        }
        .glassEffect(.regular, in: .rect(cornerRadius: 16))
        .shadow(color: .black.opacity(0.25), radius: 24, y: 10)
        .confirmationDialog("Save the changes to \(document.name)?", isPresented: $session.askingToClose) {
            Button("Save") { Task { if await session.save() { session.close() } } }
            Button("Don't Save", role: .destructive) { session.close() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your changes are lost if you don't save them.")
        }
        .task(id: session.mode == .preview) { await session.prepareToLook() }
    }

    @ViewBuilder private var preview: some View {
        if let local = session.local {
            if UTType(filenameExtension: local.pathExtension)?.conforms(to: .audiovisualContent) == true {
                MediaPlayer(file: local)
            } else {
                QuickLook(file: local)
            }
        } else {
            ZStack {
                if let problem = session.fetchProblem {
                    ContentUnavailableView("Couldn't bring the file over", systemImage: "exclamationmark.triangle",
                                           description: Text(verbatim: problem))
                } else {
                    VStack(spacing: 10) {
                        ProgressView(value: session.fetched)
                            .frame(width: 220)
                        Text("Bringing \(document.name) over from \(session.machineName): \(ByteCountFormatter.string(fromByteCount: Int64(session.fetched * Double(document.size)), countStyle: .file)) of \(ByteCountFormatter.string(fromByteCount: document.size, countStyle: .file))")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .modifier(TakesKeys())
        }
    }

    private var symbol: String {
        switch session.mode {
        case .edit: "square.and.pencil"
        case .markdown: "doc.richtext"
        case .text: "doc.plaintext"
        case .table: "tablecells"
        case .preview: "eye"
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(.secondary)
            Text(verbatim: document.shownPath)
                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
            if let problem = session.problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .lineLimit(1)
            } else if session.isNew && !session.isEdited {
                Text("New file").font(.caption).foregroundStyle(.secondary)
            } else if session.isEdited {
                Text("Edited").font(.caption).foregroundStyle(.secondary)
            } else if session.mode == .preview {
                Text(ByteCountFormatter.string(fromByteCount: document.size, countStyle: .file))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if session.canSwitch {
                Picker("", selection: $session.mode) {
                    Text("Edit").tag(OpenDocument.Mode.edit)
                    Text("View").tag(session.lookingMode)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .disabled(session.mustSaveToLook)
                .help(session.mustSaveToLook ? "Save first: the viewer shows the file as it is saved" : "")
            }
            // There whenever the file can be edited, so the buttons beside it stay where they are.
            if session.mode == .edit || session.canSwitch {
                Button("Save") { Task { await session.save() } }
                    .keyboardShortcut("s")
                    .disabled(!session.canSave)
            } else if session.mode == .preview, let local = session.local, !session.isRemote {
                Button("Open") { NSWorkspace.shared.open(local) }
                    .help("Open in the app that is this kind of file's own")
            }
            // Escape is Done's key. The table, the player, Quick Look and the page pass it on
            // when they have the keys, and it comes here; a text view keeps Escape to itself,
            // closes its find bar with it, and otherwise asks for the same as Done.
            Button("Done") { session.requestClose() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

/// A part of the viewer that is SwiftUI's own (the Markdown page, a file on its way over)
/// takes the keys while it is shown, as the text views, the table and the players do: what
/// is typed doesn't go to the prompt underneath, and Escape reaches Done.
private struct TakesKeys: ViewModifier {
    @FocusState private var hasKeys: Bool

    func body(content: Content) -> some View {
        content
            .focusable()
            .focusEffectDisabled()
            .focused($hasKeys)
            .onAppear { hasKeys = true }
    }
}

/// A film or a sound, in the system's player: it starts by itself, with the usual controls
/// (Space plays and stops, the arrows step).
private struct MediaPlayer: NSViewRepresentable {
    let file: URL

    @Environment(\.keyboardTarget) private var keyboardTarget

    final class PlayerView: AVPlayerView {
        var isKeyboardTarget = false { didSet { if isKeyboardTarget, !oldValue { takeKeyboard() } } }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if isKeyboardTarget { takeKeyboard() }
        }
    }

    func makeNSView(context: Context) -> PlayerView {
        let view = PlayerView()
        view.controlsStyle = .floating
        view.videoGravity = .resizeAspect
        view.player = AVPlayer(url: file)
        view.player?.play()
        return view
    }

    func updateNSView(_ view: PlayerView, context: Context) {
        view.isKeyboardTarget = keyboardTarget == .document
    }

    static func dismantleNSView(_ view: PlayerView, coordinator: ()) {
        view.player?.pause()
        view.player = nil
    }
}

/// A file the way Quick Look shows it: images, PDFs, office documents, source code, and
/// whatever else the Mac can preview.
private struct QuickLook: NSViewRepresentable {
    let file: URL

    @Environment(\.keyboardTarget) private var keyboardTarget

    final class PreviewView: QLPreviewView {
        var isKeyboardTarget = false { didSet { if isKeyboardTarget, !oldValue { takeKeyboard() } } }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if isKeyboardTarget { takeKeyboard() }
        }
    }

    func makeNSView(context: Context) -> PreviewView {
        let view = PreviewView(frame: .zero, style: .normal) ?? PreviewView()
        view.autostarts = true
        view.shouldCloseWithWindow = false
        view.previewItem = file as NSURL
        return view
    }

    func updateNSView(_ view: PreviewView, context: Context) {
        if (view.previewItem as? NSURL) as URL? != file { view.previewItem = file as NSURL }
        view.isKeyboardTarget = keyboardTarget == .document
    }

    static func dismantleNSView(_ view: PreviewView, coordinator: ()) {
        view.close()
    }
}

/// The scroll view around a `FindingTextView`: when its find bar goes away, the keys go
/// back to the text.
final class FindingScrollView: NSScrollView {
    override var isFindBarVisible: Bool {
        didSet {
            // By now AppKit has handed the keys from the bar's field to whatever view comes
            // next in the window (the prompt underneath): they are the text's.
            guard oldValue, !isFindBarVisible, let text = documentView else { return }
            window?.makeFirstResponder(text)
        }
    }
}

/// A text view shown over the pane. It takes the keys while they are its (`isKeyboardTarget`,
/// which what shows it sets from the pane's `keyboardTarget`). It finds:
/// ⌘F opens the find bar, ⌘G and ⇧⌘G go to the next and the previous match (the app has no
/// Find menu to do it). Escape closes the find bar when it is up, else what the text is
/// shown in (a text view keeps Escape to itself, so it has to say so; the other parts of
/// the viewer pass the key on, and it reaches Done).
///
/// It is made on a layout manager (TextKit 1) that lays out only what is looked at
/// (`allowsNonContiguousLayout`): a very long text opens at once and can be scrolled
/// straight to its end.
class FindingTextView: NSTextView {
    var onCancel: (() -> Void)?
    var isKeyboardTarget = false { didSet { if isKeyboardTarget, !oldValue { takeKeyboard() } } }

    func find(_ action: NSTextFinder.Action) {
        let item = NSMenuItem()
        item.tag = action.rawValue
        performTextFinderAction(item)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if isKeyboardTarget { takeKeyboard() }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if window?.firstResponder === self || enclosingScrollView?.isFindBarVisible == true {
            switch (flags, event.charactersIgnoringModifiers?.lowercased()) {
            case (.command, "f"): find(.showFindInterface); return true
            case (.command, "g"): find(.nextMatch); return true
            case ([.command, .shift], "g"): find(.previousMatch); return true
            default: break
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        if enclosingScrollView?.isFindBarVisible == true { find(.hideFindInterface) } else { onCancel?() }
    }

    // (A text view would otherwise offer word completions.)
    override func complete(_ sender: Any?) { cancelOperation(sender) }
}

/// A plain text view for editing: fixed-width type, undo, ⌘F, and nothing that changes
/// what is typed (no smart quotes, no spelling corrections). It shows the session's own
/// text storage and undoes with the session's own undo, so what is typed, and the way back
/// from it, are the session's and outlast the view.
struct EditorText: NSViewRepresentable {
    let storage: NSTextStorage
    let undo: UndoManager
    /// False to only read: the text can be selected, copied and searched.
    var isEditable = true
    let onCancel: () -> Void
    @Environment(\.keyboardTarget) private var keyboardTarget

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        let undo: UndoManager

        init(undo: UndoManager) { self.undo = undo }

        // (Without this the text view would use the window's undo, which the prompt uses too.)
        func undoManager(for view: NSTextView) -> UndoManager? { undo }
    }

    func makeCoordinator() -> Coordinator { Coordinator(undo: undo) }

    /// A text view on a storage that isn't its own: the storage gets a layout manager, that
    /// a text container, and the view shows the container.
    static func textView(on storage: NSTextStorage, delegate: Coordinator) -> FindingTextView {
        let layout = NSLayoutManager()
        layout.allowsNonContiguousLayout = true
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        layout.addTextContainer(container)

        let view = FindingTextView(frame: .zero, textContainer: container)
        view.delegate = delegate
        view.minSize = .zero
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.textContainerInset = NSSize(width: 12, height: 12)
        view.drawsBackground = false
        view.isRichText = false
        view.importsGraphics = false
        view.allowsUndo = true
        view.usesFindBar = true
        view.isIncrementalSearchingEnabled = true
        view.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        view.textColor = .labelColor
        view.insertionPointColor = .controlAccentColor
        // What is typed is what is saved.
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isAutomaticTextCompletionEnabled = false
        view.isAutomaticLinkDetectionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.isGrammarCheckingEnabled = false
        view.smartInsertDeleteEnabled = false
        view.setSelectedRange(NSRange(location: 0, length: 0))
        return view
    }

    /// Take a text view made by `textView(on:delegate:)` off its storage again: the storage
    /// stays (it is the session's), the view's part of the chain goes with the view.
    static func detach(_ view: NSTextView) {
        guard let container = view.textContainer, let layout = container.layoutManager else { return }
        container.textView = nil
        layout.textStorage?.removeLayoutManager(layout)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = FindingScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let view = Self.textView(on: storage, delegate: context.coordinator)
        view.isEditable = isEditable
        scroll.documentView = view
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? FindingTextView else { return }
        view.onCancel = onCancel
        if view.isEditable != isEditable { view.isEditable = isEditable }
        view.isKeyboardTarget = keyboardTarget == .document
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        if let view = scroll.documentView as? NSTextView { detach(view) }
    }
}

/// Comma- or tab-separated values.
enum SeparatedValues {
    /// The rows of a text, each a list of values. Values in double quotes may hold the
    /// separator, line breaks, and "" for a quote.
    static func rows(_ text: String, separator: Character) -> [[String]] {
        var rows: [[String]] = []
        var row: [String] = []
        var value = ""
        var quoted = false
        var characters = text.replacingOccurrences(of: "\r\n", with: "\n").makeIterator()
        var pending = characters.next()
        while let character = pending {
            pending = characters.next()
            if quoted {
                if character == "\"" {
                    if pending == "\"" { value.append("\""); pending = characters.next() } else { quoted = false }
                } else {
                    value.append(character)
                }
            } else if character == "\"", value.isEmpty {
                quoted = true
            } else if character == separator {
                row.append(value)
                value = ""
            } else if character == "\n" || character == "\r" {
                row.append(value)
                value = ""
                // A blank line isn't a row.
                if row != [""] { rows.append(row) }
                row = []
            } else {
                value.append(character)
            }
        }
        if !value.isEmpty || !row.isEmpty {
            row.append(value)
            rows.append(row)
        }
        return rows
    }

    /// A table file's values, read once: its first row names the columns.
    struct Table: Equatable, Sendable {
        /// The columns' names: as many as the widest row has values.
        private(set) var header: [String] = []
        private(set) var rows: [[String]] = []
        /// Which columns hold numbers (every value that is there is one): they sort as numbers and line up on the right.
        private(set) var numeric: [Bool] = []

        init() {}

        init(_ text: String, separator: Character) {
            var all = SeparatedValues.rows(text, separator: separator)
            header = all.isEmpty ? [] : all.removeFirst()
            rows = all
            let width = max(header.count, rows.map(\.count).max() ?? 0)
            header += Array(repeating: "", count: width - header.count)
            numeric = (0..<width).map { index in
                let values = rows.compactMap { index < $0.count && !$0[index].isEmpty ? $0[index] : nil }
                return !values.isEmpty && values.allSatisfy { Self.number($0) != nil }
            }
        }

        /// The same, read away from the main thread: a table can be long.
        @concurrent static func read(_ text: String, separator: Character) async -> Table {
            Table(text, separator: separator)
        }

        /// How much there is, in words.
        var caption: String {
            "\(rows.count.formatted()) \(rows.count == 1 ? "row" : "rows") · \(header.count) \(header.count == 1 ? "column" : "columns")"
        }

        /// A value as a number, when it is one ("1,200", "45%", "$3.50").
        static func number(_ value: String) -> Double? {
            let plain = value.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: "")
                .trimmingCharacters(in: CharacterSet(charactersIn: "%$€£"))
            guard let number = Double(plain), !number.isNaN else { return nil }
            return number
        }

        /// The rows in the order of one column's values: numbers as numbers (a missing one
        /// before all others), text the way Finder orders names. Rows with the same value
        /// stay in the order of the file, whichever way it is sorted.
        func sorted(by column: Int, ascending: Bool) -> [[String]] {
            func value(_ row: [String]) -> String { column < row.count ? row[column] : "" }
            let wanted: ComparisonResult = ascending ? .orderedAscending : .orderedDescending
            let isNumber = column < numeric.count && numeric[column]
            return rows.enumerated()
                .map { (place: $0.offset, row: $0.element, number: isNumber ? Self.number(value($0.element)) ?? -.infinity : 0) }
                .sorted { a, b in
                    let order: ComparisonResult = if isNumber {
                        a.number < b.number ? .orderedAscending : a.number > b.number ? .orderedDescending : .orderedSame
                    } else {
                        value(a.row).localizedStandardCompare(value(b.row))
                    }
                    return order == .orderedSame ? a.place < b.place : order == wanted
                }
                .map(\.row)
        }
    }
}

/// A table file as a table: its first row names the columns. Click a column's name to
/// sort by it; columns can be resized and moved, rows selected and copied (⌘C, for
/// pasting into a spreadsheet).
private struct ValuesTable: View {
    let text: String
    let separator: Character
    /// The file's values, once they are read.
    @State private var values: SeparatedValues.Table?

    var body: some View {
        VStack(spacing: 0) {
            // The table is made once there are values for it: a table without columns takes
            // no keys, and this one is to have them from the moment it is shown.
            if let values {
                ValuesTableView(values: values)
            } else {
                Color.clear
            }
            Divider()
            Text(values?.caption ?? " ")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
        }
        .task(id: text) {
            let read = await SeparatedValues.Table.read(text, separator: separator)
            // (Not when the text changed meanwhile: the reading of the newer text is the one to show.)
            if !Task.isCancelled { values = read }
        }
    }
}

private struct ValuesTableView: NSViewRepresentable {
    let values: SeparatedValues.Table
    @Environment(\.keyboardTarget) private var keyboardTarget

    final class Table: NSTableView {
        var copyRows: (() -> Void)?
        var isKeyboardTarget = false { didSet { if isKeyboardTarget, !oldValue { takeKeyboard() } } }

        @objc func copy(_ sender: Any?) { copyRows?() }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if isKeyboardTarget { takeKeyboard() }
        }
    }

    /// A row with a faint band on every other one: enough to follow a line across, on the
    /// viewer's glass (the system's own bands are made for a solid background).
    final class Row: NSTableRowView {
        var banded = false
        override func drawBackground(in dirtyRect: NSRect) {
            guard banded else { return }
            NSColor.labelColor.withAlphaComponent(0.035).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 6, dy: 0), xRadius: 5, yRadius: 5).fill()
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        /// The file's values as they were read.
        var values = SeparatedValues.Table()
        /// Its rows in the order they are shown in (a click on a column's name sorts them).
        var rows: [[String]] = []
        weak var table: NSTableView?

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let view = tableView.makeView(withIdentifier: NSUserInterfaceItemIdentifier("row"), owner: nil) as? Row ?? {
                let view = Row()
                view.identifier = NSUserInterfaceItemIdentifier("row")
                return view
            }()
            view.banded = row % 2 == 1
            view.needsDisplay = true
            return view
        }

        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            guard let column, let index = Int(column.identifier.rawValue) else { return nil }
            let id = NSUserInterfaceItemIdentifier("value")
            let cell = tableView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView ?? {
                let cell = NSTableCellView()
                let field = NSTextField(labelWithString: "")
                field.lineBreakMode = .byTruncatingTail
                field.translatesAutoresizingMaskIntoConstraints = false
                cell.addSubview(field)
                cell.textField = field
                cell.identifier = id
                NSLayoutConstraint.activate([
                    field.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
                    field.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                    field.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                ])
                return cell
            }()
            let value = index < rows[row].count ? rows[row][index] : ""
            let isNumber = index < values.numeric.count && values.numeric[index]
            cell.textField?.stringValue = value
            cell.textField?.alignment = isNumber ? .right : .natural
            cell.textField?.font = isNumber ? .monospacedDigitSystemFont(ofSize: 13, weight: .regular) : .systemFont(ofSize: 13)
            cell.textField?.textColor = value.isEmpty ? .tertiaryLabelColor : .labelColor
            cell.textField?.toolTip = value.count > 30 ? value : nil
            return cell
        }

        /// A click on a column's name: sort by that column, numbers as numbers.
        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard let sort = tableView.sortDescriptors.first, let index = sort.key.flatMap(Int.init) else { return }
            rows = values.sorted(by: index, ascending: sort.ascending)
            tableView.deselectAll(nil)
            tableView.reloadData()
        }

        /// The selected rows (all, with none selected) as tab-separated text, for pasting into a spreadsheet.
        func copyRows() {
            guard let table else { return }
            let chosen = table.selectedRowIndexes.isEmpty ? IndexSet(rows.indices) : table.selectedRowIndexes
            let lines = [values.header] + chosen.map { rows[$0] }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(lines.map { $0.joined(separator: "\t") }.joined(separator: "\n"), forType: .string)
        }

        /// Show other values: their columns, and their rows as they come in the file.
        func show(_ values: SeparatedValues.Table, in table: NSTableView) {
            guard values != self.values else { return }
            self.values = values
            rows = values.rows
            for column in table.tableColumns { table.removeTableColumn(column) }
            table.sortDescriptors = []
            let font = NSFont.systemFont(ofSize: 13)
            for (index, title) in values.header.enumerated() {
                let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(String(index)))
                column.title = title.isEmpty ? "Column \(index + 1)" : title
                column.headerCell.alignment = values.numeric[index] ? .right : .natural
                column.sortDescriptorPrototype = NSSortDescriptor(key: String(index), ascending: true)
                // As wide as what it holds, going by the first rows.
                let longest = ([column.title] + rows.prefix(200).map { index < $0.count ? $0[index] : "" })
                    .map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 60
                column.width = min(max(longest + 34, 64), 380)
                column.minWidth = 44
                table.addTableColumn(column)
            }
            // The last column takes the room that is left over, when there is some: the table
            // sees to that itself only when it is resized, and it has its size already. (Not
            // when the columns are wider than the viewer: fitting would squeeze the last one
            // down to make up for the others.)
            if table.numberOfColumns > 0, table.rect(ofColumn: table.numberOfColumns - 1).maxX < table.visibleRect.width {
                table.sizeLastColumnToFit()
            }
            table.reloadData()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        let table = Table()
        table.style = .inset
        table.backgroundColor = .clear
        table.usesAlternatingRowBackgroundColors = false
        table.gridStyleMask = []
        table.rowHeight = 26
        table.intercellSpacing = NSSize(width: 14, height: 0)
        table.allowsMultipleSelection = true
        table.allowsColumnReordering = true
        table.allowsColumnResizing = true
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        let coordinator = context.coordinator
        coordinator.table = table
        table.copyRows = { [weak coordinator] in coordinator?.copyRows() }
        scroll.documentView = table
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let table = scroll.documentView as? Table else { return }
        context.coordinator.show(values, in: table)
        table.isKeyboardTarget = keyboardTarget == .document
    }
}

extension View {
    /// Shows the editor or the viewer over this view while the pane has a file open.
    func documentViewer(_ pane: PaneModel) -> some View {
        overlay {
            if let session = pane.session {
                ZStack {
                    Color.black.opacity(0.25)
                    DocumentViewer(session: session)
                        .id(session.id)
                        .padding(.horizontal, 24)
                        .padding(.top, 64)
                        .padding(.bottom, 24)
                }
                .transition(.opacity)
            }
        }
        .animation(.snappy(duration: 0.18), value: pane.session?.id)
    }
}
