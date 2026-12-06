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

    @ObservationIgnored private let tab: Tab
    @ObservationIgnored private var entries: [DirectoryEntry] = []
    /// What the last click asked for, while it is being done.
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var isClosed = false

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

    // MARK: What the views ask for

    /// Read the folder (again).
    @discardableResult
    func load() -> Task<Void, Never> { perform { await $0.read() } }

    /// A click on a row: go into a folder, look at a file.
    @discardableResult
    func open(_ item: Item) -> Task<Void, Never> { perform { await $0.show(item) } }

    /// Show another folder; the tab moves there too. Stays where it is when that can't be done.
    @discardableResult
    func go(to path: String) -> Task<Void, Never> { perform { await $0.move(to: path) } }

    /// Show the folder this one is in.
    @discardableResult
    func up() -> Task<Void, Never> {
        perform { browser in
            if let parent = browser.parent { await browser.move(to: parent) }
        }
    }

    /// One thing at a time: what is asked for starts when what was asked for before it is
    /// done, so two fast clicks can't run into each other. (Going to a folder takes the tab
    /// along, which can't be taken back: a click that came first is finished, not dropped.)
    /// The task is over when the thing is done.
    private func perform(_ action: @escaping @MainActor (FileBrowser) async -> Void) -> Task<Void, Never> {
        let task = Task { [weak self, work] in
            await work?.value
            // (Once the browser is closed, what was asked for and hasn't started stays undone.)
            guard let self, !self.isClosed else { return }
            await action(self)
        }
        work = task
        return task
    }

    // MARK: Doing it
    // (After each wait the browser may have been closed meanwhile: then nothing more is done.)

    private func read() async {
        isLoading = true
        let listed = await tab.list(folder)
        guard !isClosed else { return }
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

    private func show(_ item: Item) async {
        guard !item.isFolder else { return await move(to: item.path) }
        let failure = await tab.view(item.path)
        guard !isClosed else { return }
        problem = failure
    }

    private func move(to path: String) async {
        guard path != folder else { return }
        let failure = await tab.goTo(path)
        // (Closed meanwhile: the tab has gone there all the same, but there is nothing left to show it in.)
        guard !isClosed else { return }
        if let failure {
            problem = failure
            return
        }
        problem = nil
        folder = path
        items = []
        await read()
    }

    func close() {
        isClosed = true
        tab.close()
    }
}

/// The file browser, over the pane: a list of the folder, and the way to it along the bottom.
struct FileBrowserView: View {
    @Bindable var browser: FileBrowser
    /// Something is open over the browser (a file it showed): the keys are that one's, the
    /// browser's shortcuts too.
    var isCovered = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ZStack {
                FileList(items: browser.items, folder: browser.folder, isLoading: browser.isLoading, isRemote: browser.isRemote,
                         onOpen: { browser.open($0) },
                         onUp: { browser.up() })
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
        .onAppear { browser.load() }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Button { browser.up() } label: { Image(systemName: "chevron.up") }
                .keyboardShortcut(isCovered ? nil : KeyboardShortcut(.upArrow, modifiers: .command))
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
                .keyboardShortcut(isCovered ? nil : KeyboardShortcut(".", modifiers: [.command, .shift]))   // as in Finder
                .help("Show the files whose names start with a dot (⇧⌘.)")
            Button("Done") { browser.close() }
                .keyboardShortcut(isCovered ? nil : .cancelAction)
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
                    Button { browser.go(to: crumb.path) } label: {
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
        // The folder itself stays in sight, however long the way to it: the bar keeps to its
        // end, also as the way gets longer or shorter.
        .defaultScrollAnchor(.trailing)
    }
}

/// The folder's files and folders: one click opens, the arrows move, Return opens, ⌫ goes
/// up, typing a name's start jumps to it. (⌘↑, ⇧⌘. and Escape are the header's buttons':
/// the table passes those keys on, and they get there.)
private struct FileList: NSViewRepresentable {
    let items: [FileBrowser.Item]
    let folder: String
    let isLoading: Bool
    let isRemote: Bool
    let onOpen: (FileBrowser.Item) -> Void
    let onUp: () -> Void
    @Environment(\.keyboardTarget) private var keyboardTarget

    final class Table: NSTableView {
        var onOpen: (() -> Void)?
        var onUp: (() -> Void)?
        /// The keys are the list's (nothing is open over the browser): it takes them when
        /// that becomes so, and when it comes into the window while that is so.
        var isKeyboardTarget = false { didSet { if isKeyboardTarget, !oldValue { takeKeyboard() } } }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if isKeyboardTarget { takeKeyboard() }
        }

        // What a list of files does with a key, on top of what any table does with it:
        // Return (and ⌘↓, as in Finder) opens the selected row, ⌫ goes up.
        override func keyDown(with event: NSEvent) {
            let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
            switch (event.specialKey, modifiers) {
            case (.carriageReturn, []), (.enter, []), (.downArrow, .command): onOpen?()
            case (.delete, []): onUp?()
            default: super.keyDown(with: event)
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        /// What is in the table, and the folder it is of.
        var items: [FileBrowser.Item] = []
        var folder = ""
        var isRemote = false
        var onOpen: (FileBrowser.Item) -> Void = { _ in }

        func numberOfRows(in tableView: NSTableView) -> Int { items.count }

        func tableView(_ tableView: NSTableView, typeSelectStringFor tableColumn: NSTableColumn?, row: Int) -> String? {
            items[row].name
        }

        private func icon(for item: FileBrowser.Item) -> NSImage {
            // The file's own icon when it is on this Mac; one for its kind when it is on a server.
            if !isRemote { return NSWorkspace.shared.icon(forFile: item.path) }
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
            onOpen(items[row])
        }

        @objc func clicked(_ sender: NSTableView) { open(row: sender.clickedRow) }

        /// Bring the table up to date with the folder as it is now.
        func show(_ list: FileList, in table: NSTableView) {
            isRemote = list.isRemote
            onOpen = list.onOpen
            let moved = list.folder != folder
            guard list.items != items || moved else { return }
            // Coming back up, the folder that was left is the one selected.
            let cameFrom = folder.hasPrefix(list.folder == "/" ? "/" : list.folder + "/") ? folder : nil
            items = list.items
            table.reloadData()
            if moved || table.selectedRow < 0, !items.isEmpty {
                let row = cameFrom.flatMap { left in items.firstIndex { left == $0.path || left.hasPrefix($0.path + "/") } } ?? 0
                table.selectRowIndexes([row], byExtendingSelection: false)
                table.scrollRowToVisible(row)
            }
            if !items.isEmpty || !list.isLoading { folder = list.folder }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let table = Table()
        table.style = .inset
        table.backgroundColor = .clear
        table.headerView = nil
        table.rowHeight = 28
        table.allowsMultipleSelection = false
        table.allowsEmptySelection = true
        table.allowsTypeSelect = true
        table.intercellSpacing = NSSize(width: 0, height: 2)
        // One column, as wide as the list: the table keeps it so.
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        let coordinator = context.coordinator
        table.dataSource = coordinator
        table.delegate = coordinator
        table.target = coordinator
        table.action = #selector(Coordinator.clicked(_:))
        table.onOpen = { [weak coordinator, weak table] in
            if let table { coordinator?.open(row: table.selectedRow) }
        }
        scroll.documentView = table
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let table = scroll.documentView as? Table else { return }
        table.onUp = onUp
        context.coordinator.show(self, in: table)
        table.isKeyboardTarget = keyboardTarget == .fileBrowser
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
                    FileBrowserView(browser: browser, isCovered: pane.session != nil)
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
