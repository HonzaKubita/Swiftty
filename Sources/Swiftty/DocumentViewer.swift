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
final class DocumentSession: Identifiable {
    /// What the session needs of the tab the file belongs to.
    struct Tab {
        /// Save a text file on the tab's machine; returns what went wrong, if anything.
        var write: @MainActor (_ text: String, _ path: String) async -> String?
        /// Where the viewer can read the file from (a copy, for a file on a server); nil when it couldn't be brought over.
        var localFile: @MainActor (_ document: OpenDocument, _ progress: @escaping @MainActor (Double) -> Void) async -> URL?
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

    /// The text as it is in the editor.
    var text: String
    var mode: OpenDocument.Mode
    /// The text as it is in the file.
    private(set) var saved: String
    private(set) var isNew: Bool
    private(set) var problem: String?
    private(set) var saving = false
    /// The person asked to close with changes that aren't saved: they are being asked what to do.
    var askingToClose = false
    /// The file where the viewer can read it: itself on this Mac, a copy when it is on a server.
    private(set) var local: URL?
    /// How much of a server's file has come over, 0 to 1.
    private(set) var fetched = 0.0
    private(set) var fetchFailed = false

    nonisolated var id: UUID { document.id }
    var isRemote: Bool { tab.isRemote }
    var machineName: String { tab.machineName }

    init(_ document: OpenDocument, tab: Tab) {
        self.document = document
        self.tab = tab
        text = document.text ?? ""
        saved = document.text ?? ""
        mode = document.mode
        isNew = document.isNew
    }

    var isEdited: Bool { text != saved }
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
        fetchFailed = false
        fetched = 0
        let file = await tab.localFile(document) { [weak self] in self?.fetched = $0 }
        guard !Task.isCancelled else { return }
        local = file
        fetchFailed = file == nil
    }

    /// Escape or Done: close, asking first when there are changes that aren't saved.
    func requestClose() {
        if isEdited { askingToClose = true } else { close() }
    }

    func close() {
        askingToClose = false
        tab.discardCopy(document)
        tab.close()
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
                EditorText(text: $session.text, onEscape: { session.requestClose() })
            case .text:
                EditorText(text: $session.text, isEditable: false, onEscape: { session.requestClose() })
            case .markdown:
                MarkdownPage(text: session.text)
            case .table:
                ValuesTable(text: session.text, separator: document.separator ?? ",")
            case .preview:
                preview
            }
        }
        .glassEffect(.regular, in: .rect(cornerRadius: 16))
        .shadow(color: .black.opacity(0.25), radius: 24, y: 10)
        .onExitCommand { session.requestClose() }
        .confirmationDialog("Save the changes to \(document.name)?", isPresented: $session.askingToClose) {
            Button("Save") { Task { if await session.save() { session.close() } } }
            Button("Don't Save", role: .destructive) { session.close() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your changes are lost if you don't save them.")
        }
        .task(id: session.mode == .preview) { await session.prepareToLook() }
        .background(EscapeKey(isOn: ![.edit, .text].contains(session.mode) && !session.askingToClose) { session.requestClose() })
    }

    @ViewBuilder private var preview: some View {
        if let local = session.local {
            if UTType(filenameExtension: local.pathExtension)?.conforms(to: .audiovisualContent) == true {
                MediaPlayer(file: local)
            } else {
                QuickLook(file: local)
            }
        } else if session.fetchFailed {
            ContentUnavailableView("Couldn't bring the file over", systemImage: "exclamationmark.triangle",
                                   description: Text("The connection to \(session.machineName) may be gone."))
        } else {
            VStack(spacing: 10) {
                ProgressView(value: session.fetched)
                    .frame(width: 220)
                Text("Bringing \(document.name) over from \(session.machineName): \(ByteCountFormatter.string(fromByteCount: Int64(session.fetched * Double(document.size)), countStyle: .file)) of \(ByteCountFormatter.string(fromByteCount: document.size, countStyle: .file))")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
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
            Button("Done") { session.requestClose() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

/// Escape, whatever has the keys: the page, the table, the picture and the player don't
/// pass it on. (The text views see to their own Escape, which first closes the find bar.)
private struct EscapeKey: NSViewRepresentable {
    let isOn: Bool
    let action: () -> Void

    final class Coordinator {
        var isOn = false
        var action: () -> Void = {}
        var monitor: Any?
        weak var view: NSView?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let coordinator = context.coordinator
        coordinator.view = view
        coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak coordinator] event in
            guard let coordinator, coordinator.isOn, event.keyCode == 53,
                  event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
                  let window = coordinator.view?.window, event.window === window, window.attachedSheet == nil else { return event }
            coordinator.action()
            return nil
        }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.isOn = isOn
        context.coordinator.action = action
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        if let monitor = coordinator.monitor { NSEvent.removeMonitor(monitor) }
        coordinator.monitor = nil
    }
}

/// A film or a sound, in the system's player: it starts by itself, with the usual controls
/// (Space plays and stops, the arrows step).
private struct MediaPlayer: NSViewRepresentable {
    let file: URL

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .floating
        view.videoGravity = .resizeAspect
        view.player = AVPlayer(url: file)
        view.player?.play()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { view.window?.makeFirstResponder(view) }
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {}

    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) {
        view.player?.pause()
        view.player = nil
    }
}

/// A file the way Quick Look shows it: images, PDFs, office documents, source code, and
/// whatever else the Mac can preview.
private struct QuickLook: NSViewRepresentable {
    let file: URL

    func makeNSView(context: Context) -> QLPreviewView {
        let view = QLPreviewView(frame: .zero, style: .normal) ?? QLPreviewView()
        view.autostarts = true
        view.shouldCloseWithWindow = false
        view.previewItem = file as NSURL
        return view
    }

    func updateNSView(_ view: QLPreviewView, context: Context) {
        if (view.previewItem as? NSURL) as URL? != file { view.previewItem = file as NSURL }
    }

    static func dismantleNSView(_ view: QLPreviewView, coordinator: ()) {
        view.close()
    }
}

/// The scroll view around a `FindingTextView`: when its find bar goes away, the keys go
/// back to the text (AppKit would hand them to whatever view comes next in the window).
final class FindingScrollView: NSScrollView {
    override var isFindBarVisible: Bool {
        didSet {
            guard oldValue, !isFindBarVisible, let text = documentView else { return }
            DispatchQueue.main.async { text.window?.makeFirstResponder(text) }
        }
    }
}

/// A text view that finds: ⌘F opens the find bar, ⌘G and ⇧⌘G go to the next and the
/// previous match. (The app has no Find menu to do it.)
class FindingTextView: NSTextView {
    func find(_ action: NSTextFinder.Action) {
        let item = NSMenuItem()
        item.tag = action.rawValue
        performTextFinderAction(item)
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
}

/// A plain text view for editing: fixed-width type, undo, ⌘F, and nothing that changes
/// what is typed (no smart quotes, no spelling corrections).
private struct EditorText: NSViewRepresentable {
    @Binding var text: String
    /// False to only read: the text can be selected, copied and searched.
    var isEditable = true
    let onEscape: () -> Void

    final class TextView: FindingTextView {
        var onEscape: (() -> Void)?
        // Escape closes the find bar when it is up, else the editor (a text view would
        // otherwise offer word completions).
        override func cancelOperation(_ sender: Any?) {
            if enclosingScrollView?.isFindBarVisible == true { find(.hideFindInterface) } else { onEscape?() }
        }
        override func complete(_ sender: Any?) { cancelOperation(sender) }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        init(text: Binding<String>) { self.text = text }

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            text.wrappedValue = view.string
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = FindingScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true

        let view = TextView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        view.onEscape = onEscape
        view.delegate = context.coordinator
        view.minSize = .zero
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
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
        view.layoutManager?.allowsNonContiguousLayout = true
        view.string = text
        view.setSelectedRange(NSRange(location: 0, length: 0))
        view.isEditable = isEditable
        scroll.documentView = view
        // Once it is in its window, typing goes to it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { view.window?.makeFirstResponder(view) }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.text = $text
        guard let view = scroll.documentView as? TextView else { return }
        view.onEscape = onEscape
        // The text changed from outside the view (never while typing: then they are the same).
        if view.string != text { view.string = text }
        if view.isEditable != isEditable { view.isEditable = isEditable }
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
}

/// A table file as a table: its first row names the columns. Click a column's name to
/// sort by it; columns can be resized and moved, rows selected and copied (⌘C, for
/// pasting into a spreadsheet).
private struct ValuesTable: View {
    let text: String
    let separator: Character
    @State private var shape = ""

    var body: some View {
        VStack(spacing: 0) {
            ValuesTableView(text: text, separator: separator, shape: $shape)
            Divider()
            Text(shape)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
        }
    }
}

private struct ValuesTableView: NSViewRepresentable {
    let text: String
    let separator: Character
    @Binding var shape: String

    final class Table: NSTableView {
        var copyRows: (() -> Void)?
        @objc func copy(_ sender: Any?) { copyRows?() }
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

    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var text = ""
        var header: [String] = []
        var rows: [[String]] = []
        /// Which columns hold numbers (every value that is there is one): they sort as numbers and line up on the right.
        var numeric: [Bool] = []
        weak var table: NSTableView?
        var shape: Binding<String>?

        static func number(_ value: String) -> Double? {
            let plain = value.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: "")
                .trimmingCharacters(in: CharacterSet(charactersIn: "%$€£"))
            return plain.isEmpty ? nil : Double(plain)
        }

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat { 26 }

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
            let isNumber = index < numeric.count && numeric[index]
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
            let isNumber = index < numeric.count && numeric[index]
            func value(_ row: [String]) -> String { index < row.count ? row[index] : "" }
            rows.sort { a, b in
                let ordered: Bool
                if isNumber {
                    ordered = (Self.number(value(a)) ?? -.infinity) < (Self.number(value(b)) ?? -.infinity)
                } else {
                    ordered = value(a).localizedStandardCompare(value(b)) == .orderedAscending
                }
                return sort.ascending ? ordered : !ordered && value(a) != value(b)
            }
            tableView.deselectAll(nil)
            tableView.reloadData()
        }

        /// The selected rows (all, with none selected) as tab-separated text, for pasting into a spreadsheet.
        func copyRows() {
            guard let table else { return }
            let chosen = table.selectedRowIndexes.isEmpty ? IndexSet(rows.indices) : table.selectedRowIndexes
            let lines = [header] + chosen.map { rows[$0] }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(lines.map { $0.joined(separator: "\t") }.joined(separator: "\n"), forType: .string)
        }

        func load(_ text: String, separator: Character, into table: NSTableView) {
            guard text != self.text || table.tableColumns.isEmpty else { return }
            self.text = text
            var all = SeparatedValues.rows(text, separator: separator)
            header = all.isEmpty ? [] : all.removeFirst()
            rows = all
            let width = max(header.count, rows.map(\.count).max() ?? 0)
            while header.count < width { header.append("") }
            numeric = (0..<width).map { index in
                let values = rows.compactMap { index < $0.count && !$0[index].isEmpty ? $0[index] : nil }
                return !values.isEmpty && values.allSatisfy { Self.number($0) != nil }
            }
            for column in table.tableColumns { table.removeTableColumn(column) }
            table.sortDescriptors = []
            let font = NSFont.systemFont(ofSize: 13)
            for (index, title) in header.enumerated() {
                let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(String(index)))
                column.title = title.isEmpty ? "Column \(index + 1)" : title
                column.headerCell.alignment = numeric[index] ? .right : .natural
                column.sortDescriptorPrototype = NSSortDescriptor(key: String(index), ascending: true)
                // As wide as what it holds, going by the first rows.
                let longest = ([column.title] + rows.prefix(200).map { index < $0.count ? $0[index] : "" })
                    .map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 60
                column.width = min(max(longest + 34, 64), 380)
                column.minWidth = 44
                table.addTableColumn(column)
            }
            table.reloadData()
            let said = "\(rows.count.formatted()) \(rows.count == 1 ? "row" : "rows") · \(width) \(width == 1 ? "column" : "columns")"
            DispatchQueue.main.async { [shape] in shape?.wrappedValue = said }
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
        table.intercellSpacing = NSSize(width: 14, height: 0)
        table.allowsMultipleSelection = true
        table.allowsColumnReordering = true
        table.allowsColumnResizing = true
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        let coordinator = context.coordinator
        coordinator.table = table
        coordinator.shape = $shape
        table.copyRows = { [weak coordinator] in coordinator?.copyRows() }
        scroll.documentView = table
        coordinator.load(text, separator: separator, into: table)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            table.sizeLastColumnToFit()
            table.window?.makeFirstResponder(table)
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let table = scroll.documentView as? NSTableView else { return }
        context.coordinator.shape = $shape
        context.coordinator.load(text, separator: separator, into: table)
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
