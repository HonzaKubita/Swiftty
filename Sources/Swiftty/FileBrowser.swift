import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The file browser: the tab's folder as a list to click through, opened by Swiftty's own
/// `browse` command (which is what a click on the folder pill runs). A click on a folder
/// goes there, and takes the tab along; a click on a file shows it in the viewer. The
/// folders are the tab's machine's, read through its backend, so it works on a server too.
@MainActor
@Observable
final class FileBrowser: Identifiable {
    /// What the browser needs of the tab it belongs to.
    struct Tab {
        /// What a folder holds; nil when it can't be read.
        var list: @MainActor (_ folder: String) async -> [DirectoryEntry]?
        /// Make a folder the tab's own; returns what went wrong, if anything.
        var goTo: @MainActor (_ folder: String) async -> String?
        /// Show a file in the viewer; returns what went wrong, if anything.
        var view: @MainActor (_ file: String) async -> String?
        /// The browser is done with.
        var close: @MainActor () -> Void = {}
        var home: String?
        var isRemote = false
        var machineName = "This Mac"
    }

    struct Item: Identifiable, Equatable {
        var name: String
        /// Its absolute path on the tab's machine.
        var path: String
        var isFolder: Bool
        var isProgram = false
        var id: String { path }
    }

    /// A folder on the way from the top to the one being shown, for the path bar.
    struct Crumb: Identifiable, Equatable {
        var name: String
        var path: String
        var id: String { path }
    }

    nonisolated let id = UUID()
    /// The folder being shown (the tab's own, once it has gone along).
    private(set) var folder: String
    /// The folder the browser opened on.
    let start: String
    /// What the folder holds: folders first, each kind by name the way Finder orders names.
    private(set) var items: [Item] = []
    private(set) var isLoading = true
    private(set) var problem: String?
    /// Files and folders whose names start with a dot are shown too.
    var showsHidden = false { didSet { if showsHidden != oldValue { arrange() } } }
    /// Goes up each time the keys should go (back) to the list.
    private(set) var focusRequests = 0

    @ObservationIgnored private let tab: Tab
    @ObservationIgnored private var entries: [DirectoryEntry] = []
    @ObservationIgnored private var round = 0

    var isRemote: Bool { tab.isRemote }
    var machineName: String { tab.machineName }

    init(folder: String, tab: Tab) {
        self.folder = folder
        start = folder
        self.tab = tab
    }

    var name: String { folder == "/" ? "/" : (folder as NSString).lastPathComponent }

    /// The folder this one is in; nil at the top.
    var parent: String? { folder == "/" ? nil : (folder as NSString).deletingLastPathComponent }

    /// From the top of the machine down to this folder.
    var crumbs: [Crumb] {
        var out = [Crumb(name: tab.machineName, path: "/")]
        var path = ""
        for part in folder.split(separator: "/") {
            path += "/" + part
            out.append(Crumb(name: String(part), path: path))
        }
        return out
    }

    /// Read the folder (again).
    func load() async {
        round += 1
        let mine = round
        isLoading = true
        let listed = await tab.list(folder)
        guard mine == round else { return }
        isLoading = false
        entries = listed ?? []
        if listed == nil { problem = "Can't read this folder" }
        arrange()
    }

    private func arrange() {
        let base = folder == "/" ? "" : folder
        items = entries
            .filter { showsHidden || !$0.name.hasPrefix(".") }
            .map { Item(name: $0.name, path: base + "/" + $0.name, isFolder: $0.isDirectory, isProgram: $0.isExecutable) }
            .sorted { a, b in
                if a.isFolder != b.isFolder { return a.isFolder }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
    }

    /// A click on a row: go into a folder, look at a file.
    func open(_ item: Item) async {
        if item.isFolder {
            await go(to: item.path)
        } else {
            problem = await tab.view(item.path)
        }
    }

    /// Show another folder; the tab moves there too. Stays where it is when that can't be done.
    func go(to path: String) async {
        guard path != folder else { return }
        if let failure = await tab.goTo(path) {
            problem = failure
            return
        }
        problem = nil
        folder = path
        items = []
        await load()
    }

    func up() async {
        if let parent { await go(to: parent) }
    }

    /// The keys belong to the list again (the viewer that was over it closed).
    func focus() { focusRequests += 1 }

    func close() { tab.close() }
}

/// The file browser, over the pane: a list of the folder, and the way to it along the bottom.
struct FileBrowserView: View {
    @Bindable var browser: FileBrowser
    @State private var pathEnd = ScrollPosition(edge: .trailing)

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ZStack {
                FileList(browser: browser)
                if browser.items.isEmpty && !browser.isLoading {
                    Text(browser.problem ?? "Nothing in this folder")
                        .foregroundStyle(.secondary)
                }
            }
            Divider()
            pathBar
        }
        .glassEffect(.regular, in: .rect(cornerRadius: 16))
        .shadow(color: .black.opacity(0.25), radius: 24, y: 10)
        .task { await browser.load() }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Button { Task { await browser.up() } } label: { Image(systemName: "chevron.up") }
                .disabled(browser.parent == nil)
                .help("The folder this one is in (⌘↑)")
            Image(systemName: "folder.fill")
                .foregroundStyle(.tint)
            Text(verbatim: browser.name)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
                .truncationMode(.middle)
            if let problem = browser.problem, !browser.items.isEmpty {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .lineLimit(1)
            } else if !browser.isLoading {
                Text("\(browser.items.count.formatted()) \(browser.items.count == 1 ? "item" : "items")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Toggle(isOn: $browser.showsHidden) { Image(systemName: browser.showsHidden ? "eye" : "eye.slash") }
                .toggleStyle(.button)
                .help("Show the files whose names start with a dot (⇧⌘.)")
            Button("Done") { browser.close() }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    /// The way to the folder, as Finder's path bar shows it: each step is a click away.
    private var pathBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                ForEach(Array(browser.crumbs.enumerated()), id: \.element.id) { index, crumb in
                    if index > 0 {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    Button { Task { await browser.go(to: crumb.path) } } label: {
                        Label {
                            Text(verbatim: crumb.name)
                        } icon: {
                            Image(systemName: index == 0 ? (browser.isRemote ? "server.rack" : "laptopcomputer") : "folder.fill")
                                .foregroundStyle(index == 0 ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint))
                        }
                        .font(.system(size: 11))
                        .padding(.horizontal, 5).padding(.vertical, 3)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(crumb.path == browser.folder ? .primary : .secondary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
        }
        // The folder itself stays in sight, however long the way to it: the bar keeps to its end.
        .scrollPosition($pathEnd)
        .defaultScrollAnchor(.trailing)
        .onChange(of: browser.folder) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { withAnimation(.snappy) { pathEnd.scrollTo(edge: .trailing) } }
        }
    }
}

/// The folder's files and folders: one click opens, the arrows move, Return opens, ⌘↑ (or ⌫)
/// goes up, typing a name's start jumps to it, Escape closes.
private struct FileList: NSViewRepresentable {
    let browser: FileBrowser

    final class Table: NSTableView {
        var onKey: ((NSEvent) -> Bool)?
        override func keyDown(with event: NSEvent) {
            if onKey?(event) != true { super.keyDown(with: event) }
        }
        override func cancelOperation(_ sender: Any?) { _ = onKey?(NSEvent()) }
        // Keys with ⌘ come this way first, and some never come as a key press at all.
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if window?.firstResponder === self, event.type == .keyDown, onKey?(event) == true { return true }
            return super.performKeyEquivalent(with: event)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        let browser: FileBrowser
        var items: [FileBrowser.Item] = []
        var folder = ""
        var focusRequests = -1
        weak var table: NSTableView?

        init(browser: FileBrowser) { self.browser = browser }

        func numberOfRows(in tableView: NSTableView) -> Int { items.count }

        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat { 28 }

        func tableView(_ tableView: NSTableView, typeSelectStringFor tableColumn: NSTableColumn?, row: Int) -> String? {
            items[row].name
        }

        private func icon(for item: FileBrowser.Item) -> NSImage {
            // The file's own icon when it is on this Mac; one for its kind when it is on a server.
            if !browser.isRemote { return NSWorkspace.shared.icon(forFile: item.path) }
            if item.isFolder { return NSWorkspace.shared.icon(for: .folder) }
            let kind = UTType(filenameExtension: (item.name as NSString).pathExtension) ?? (item.isProgram ? .unixExecutable : .data)
            return NSWorkspace.shared.icon(for: kind)
        }

        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            let id = NSUserInterfaceItemIdentifier("item")
            let cell = tableView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView ?? {
                let cell = NSTableCellView()
                let image = NSImageView()
                let field = NSTextField(labelWithString: "")
                let chevron = NSImageView(image: NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil) ?? NSImage())
                chevron.contentTintColor = .tertiaryLabelColor
                chevron.symbolConfiguration = .init(pointSize: 9, weight: .semibold)
                chevron.identifier = NSUserInterfaceItemIdentifier("chevron")
                field.lineBreakMode = .byTruncatingMiddle
                field.font = .systemFont(ofSize: 13)
                for view in [image, field, chevron] {
                    view.translatesAutoresizingMaskIntoConstraints = false
                    cell.addSubview(view)
                }
                cell.imageView = image
                cell.textField = field
                cell.identifier = id
                NSLayoutConstraint.activate([
                    image.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
                    image.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                    image.widthAnchor.constraint(equalToConstant: 18), image.heightAnchor.constraint(equalToConstant: 18),
                    field.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 8),
                    field.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                    field.trailingAnchor.constraint(lessThanOrEqualTo: chevron.leadingAnchor, constant: -8),
                    chevron.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
                    chevron.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                ])
                return cell
            }()
            let item = items[row]
            cell.textField?.stringValue = item.name
            cell.textField?.textColor = item.name.hasPrefix(".") ? .secondaryLabelColor : .labelColor
            cell.imageView?.image = icon(for: item)
            cell.subviews.first { $0.identifier?.rawValue == "chevron" }?.isHidden = !item.isFolder
            return cell
        }

        func open(row: Int) {
            guard items.indices.contains(row) else { return }
            let item = items[row]
            Task { await browser.open(item) }
        }

        @objc func clicked(_ sender: NSTableView) { open(row: sender.clickedRow) }

        /// The keys the list answers itself. True when the key was one of them.
        func key(_ event: NSEvent) -> Bool {
            guard let table else { return false }
            // (An event with no type is Escape, from cancelOperation.)
            guard event.type == .keyDown else { browser.close(); return true }
            let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
            if flags == [.command, .shift], event.charactersIgnoringModifiers == "." {   // ⇧⌘., as in Finder
                browser.showsHidden.toggle()
                return true
            }
            switch (event.keyCode, flags) {
            case (36, []), (76, []), (125, .command):   // Return, Enter, ⌘↓
                open(row: table.selectedRow)
            case (126, .command), (51, []):             // ⌘↑, ⌫
                Task { await browser.up() }
            case (53, []):
                browser.close()
            default:
                return false
            }
            return true
        }

        func show(in table: NSTableView) {
            let moved = browser.folder != folder
            if browser.items != items || moved {
                // Coming back up, the folder that was left is the one selected.
                let cameFrom = folder.hasPrefix(browser.folder == "/" ? "/" : browser.folder + "/") ? folder : nil
                items = browser.items
                table.reloadData()
                if moved || table.selectedRow < 0, !items.isEmpty {
                    let row = cameFrom.flatMap { left in items.firstIndex { left == $0.path || left.hasPrefix($0.path + "/") } } ?? 0
                    table.selectRowIndexes([row], byExtendingSelection: false)
                    table.scrollRowToVisible(row)
                }
                if !items.isEmpty || !browser.isLoading { folder = browser.folder }
            }
            if browser.focusRequests != focusRequests {
                focusRequests = browser.focusRequests
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { table.window?.makeFirstResponder(table) }
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(browser: browser) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let table = Table()
        table.style = .inset
        table.backgroundColor = .clear
        table.headerView = nil
        table.allowsMultipleSelection = false
        table.allowsEmptySelection = true
        table.allowsTypeSelect = true
        table.intercellSpacing = NSSize(width: 0, height: 2)
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        let coordinator = context.coordinator
        coordinator.table = table
        table.dataSource = coordinator
        table.delegate = coordinator
        table.target = coordinator
        table.action = #selector(Coordinator.clicked(_:))
        table.onKey = { [weak coordinator] in coordinator?.key($0) ?? false }
        scroll.documentView = table
        coordinator.show(in: table)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        // Read here, so a change to any of them brings the list up to date.
        _ = (browser.items, browser.folder, browser.focusRequests, browser.isLoading)
        guard let table = scroll.documentView as? NSTableView else { return }
        table.sizeLastColumnToFit()
        context.coordinator.show(in: table)
    }
}

extension View {
    /// Shows the file browser over this view while the pane has one open.
    func fileBrowser(_ pane: PaneModel) -> some View {
        overlay {
            if let browser = pane.browser {
                ZStack {
                    Color.black.opacity(0.25)
                        .onTapGesture { browser.close() }
                    FileBrowserView(browser: browser)
                        .id(browser.id)
                        .frame(maxWidth: 620)
                        .padding(.horizontal, 24)
                        .padding(.top, 64)
                        .padding(.bottom, 24)
                }
                .transition(.opacity)
            }
        }
        .animation(.snappy(duration: 0.18), value: pane.browser?.id)
    }
}
