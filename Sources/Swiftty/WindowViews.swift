import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// One Swiftty window, for as long as it is open: its state is made when the window
/// appears, and the shells in it end when the window closes.
struct TerminalWindowView: View {
    /// What the window was opened for.
    let request: WindowRequest
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var state: WindowState?

    var body: some View {
        ZStack {
            if let state {
                TerminalWindowContent(state: state)
            } else {
                Color(nsColor: .textBackgroundColor)
            }
        }
        .onAppear { if state == nil { state = app.windowOpened(request) } }
        // The window closed (its close button, Close Window, or its last tab went).
        .onDisappear { if let state { app.windowClosed(state) } }
        // The last tab closed: the window goes with it.
        .onChange(of: state?.isEmpty) { if state?.isEmpty == true { dismiss() } }
    }
}

/// A window's contents: tabs in the toolbar (Safari style) and in the sidebar, grouped by
/// the host they run on.
private struct TerminalWindowContent: View {
    @Bindable var state: WindowState
    @Environment(AppModel.self) private var app
    @Environment(\.appearsActive) private var appearsActive
    @State private var sidebar = NavigationSplitViewVisibility.all

    private var sidebarIsClosed: Bool { sidebar == .detailOnly }
    /// The window's bar is there: for the tabs, or with the sidebar closed for the sidebar's button.
    private var showsBar: Bool { app.settings.showTabBar || sidebarIsClosed }

    var body: some View {
        NavigationSplitView(columnVisibility: $sidebar) {
            TabsSidebar(state: state)
                .navigationSplitViewColumnWidth(min: 200, ideal: 230, max: 320)
                // The window's buttons and the sidebar's are over the sidebar's top: the list
                // starts below them, and the room beside them moves the window.
                .safeAreaInset(edge: .top, spacing: 0) {
                    if !state.isFullScreen {
                        TitleBarContent {
                            WindowBar.DragArea().frame(height: WindowBar.height)
                        }
                    } else if showsBar {
                        // In full screen nothing is over the sidebar's top: the list starts
                        // there, a little off the screen's edge.
                        Color.clear.frame(height: 8)
                    } else {
                        // (The sidebar's button is the window's own in full screen, at the
                        // left end of the window's bar: without that bar, it is here.)
                        TitleBarContent {
                            SidebarButton(sidebar: $sidebar)
                                .padding(.trailing, SidebarButton.inset)
                                .frame(maxWidth: .infinity, alignment: .trailing)
                                .frame(height: WindowBar.height)
                        }
                    }
                }
                // Up to the window's top edge: the row is where a title bar would be.
                .ignoresSafeArea(.container, edges: .top)
                // In full screen the system's toolbar is without its sidebar button: the
                // window's own is the one there. (Said on the sidebar, whose button it is.)
                .toolbar(removing: state.isFullScreen ? .sidebarToggle : nil)
        } detail: {
            // (In a container of its own: the bar belongs to the window, not to the tab
            // that is shown, which is another view for every tab.)
            ZStack { detail }
                // The tabs along the top, in a bar of the window's own: the system's toolbar
                // sizes its items itself and keeps right clicks to itself. With the sidebar
                // closed the bar is there even without the tabs, for the sidebar's button.
                .safeAreaInset(edge: .top, spacing: 0) {
                    if showsBar {
                        WindowBar(state: state, sidebar: $sidebar, showsTabs: app.settings.showTabBar)
                    }
                }
                .ignoresSafeArea(.container, edges: .top)
        }
        .navigationTitle(state.selectedTab?.title ?? "Swiftty")
        .toolbar(removing: .title)
        // (The system's toolbar is still there, for the one thing it holds: the split view's
        // own sidebar button. With it the title bar is as tall as the window's bar, and the
        // window's buttons are level with the tabs.)
        // In full screen the system draws its toolbar as a band of its own over the window's
        // top, which would cover the window's bar: there it comes down with the menu bar, and
        // the window's bar has a sidebar button of its own (`SidebarButton`).
        .windowToolbarFullScreenVisibility(.onHover)
        .background { FullScreenObserver { state.fullScreenChanged(to: $0) } }
        .hostPicker(state)
        .closeConfirmation(state)
        // The window that has the keyboard is the one the menu's commands act on: said when
        // the window's contents first appear, and at every change after.
        .onChange(of: appearsActive, initial: true) { app.setActive(state, appearsActive) }
        .sheet(item: $state.sheet, onDismiss: { state.sheetDismissed() }) { sheet in
            switch sheet {
            case .welcome:
                OnboardingView()
            case .whatsNew(let version):
                WhatsNewView(notes: .carried, version: version)
            case .startupFile(let file, let offered):
                StartupFileSheet(file: file, dismissTitle: offered ? "Not Now" : "Cancel")
            case .addHost:
                AddHostSheet(window: state)
            case .connect(let request):
                ConnectSheet(window: state, request: request)
            }
        }
    }

    @ViewBuilder private var detail: some View {
        if let tab = state.selectedTab {
            TabPanes(tab: tab, window: state)
                .id(tab.id)
                .transition(.opacity)
        } else {
            Color(nsColor: .textBackgroundColor)
        }
    }
}

/// Asks before closing a tab that still has a command running.
private struct CloseConfirmation: ViewModifier {
    @Bindable var state: WindowState

    func body(content: Content) -> some View {
        content.confirmationDialog("Close “\(state.closing?.title ?? "")”?", isPresented: $state.isAskingToClose,
                                   titleVisibility: .visible, presenting: state.closing) { tab in
            Button("Close Tab", role: .destructive) { state.close(tab) }
            Button("Cancel", role: .cancel) { state.closing = nil }
        } message: { _ in
            Text("A command is still running in it. Closing the tab ends it.")
        }
        .confirmationDialog("Close this pane?", isPresented: $state.isAskingToClosePane,
                            titleVisibility: .visible, presenting: state.closingPane) { pane in
            Button("Close Pane", role: .destructive) { state.close(pane) }
            Button("Cancel", role: .cancel) { state.closingPane = nil }
        } message: { _ in
            Text("A command is still running in it. Closing the pane ends it.")
        }
    }
}

extension View {
    /// Asks before closing a tab that still has a command running.
    func closeConfirmation(_ state: WindowState) -> some View {
        modifier(CloseConfirmation(state: state))
    }
}

/// Safari-style tabs: equal widths sharing the toolbar, a soft fill on every tab, and
/// Liquid Glass on the selected one.
struct TabStrip: View {
    let state: WindowState
    /// How tall the strip is. The tabs are as tall as tabs are; the room above and below
    /// them is the strip's too, for a tab dragged over it.
    var height: CGFloat = 30
    @Namespace private var glass

    /// Space between tabs.
    static let spacing: CGFloat = 6
    /// With more tabs than this, each is as wide as if there were this many, and the strip scrolls.
    private static let mostTabsInSight = 8

    var body: some View {
        HStack(spacing: Self.spacing / 2) {
            // The tabs share the strip's room equally (like Safari's).
            // With more tabs than fit at their narrowest, the strip scrolls.
            ScrollView(.horizontal) { tabs }
                .scrollIndicators(.never)
                // (Room at both ends for the line that shows where a dragged tab would go.)
                .contentMargins(.horizontal, Self.spacing / 2, for: .scrollContent)

            Button {
                state.newTab()
            } label: {
                Image(systemName: "plus").font(.system(size: 12, weight: .medium)).frame(width: 28, height: 28).contentShape(.circle)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .circle)
            .help("New Tab" + AppSettings.shared.hint(.newTab))
        }
        .frame(height: height)
    }

    private var tabs: some View {
        // Each tab is in a slot: an equal share of the strip's width and all of its height.
        // The slots lie edge to edge, so a tab dragged anywhere over the strip is over one.
        HStack(spacing: 0) {
            ForEach(state.tabs) { tab in
                TabChip(state: state, tab: tab, selected: tab == state.selectedTab, namespace: glass)
                    .modifier(TabSlot(tab: tab, state: state, place: .strip, namespace: glass,
                                      slotsInSight: min(max(state.tabs.count, 1), Self.mostTabsInSight)))
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
            }
        }
    }
}

struct TabChip: View {
    let state: WindowState
    let tab: TabModel
    let selected: Bool
    let namespace: Namespace.ID
    @State private var hovering = false

    private var renaming: Bool { state.renaming == .init(tab: tab, place: .strip) }

    var body: some View {
        ZStack {
            HStack(spacing: 5) {
                if tab.isBusy { ProgressView().controlSize(.mini) }
                if let icon = tab.icon {
                    Image(systemName: icon).symbolVariant(.fill).font(.system(size: 11)).foregroundStyle(selected ? .primary : .secondary)
                } else if !tab.host.isLocal {
                    Image(systemName: "server.rack").font(.system(size: 9)).foregroundStyle(.secondary).help(tab.host.name)
                }
                if renaming {
                    RenameField(state: state, initial: tab.customName ?? "", placeholder: tab.title) { name in
                        state.renaming = nil
                        if let name { tab.customName = name }
                    }
                } else {
                    Text(tab.title)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .font(.system(size: 12, weight: selected ? .semibold : .regular))
                        .foregroundStyle(selected ? .primary : .secondary)
                }
            }
            .padding(.horizontal, 24)
            HStack {
                if hovering && !renaming {
                    Button {
                        state.requestClose(tab)
                    } label: {
                        Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).frame(width: 18, height: 18)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .background(.quaternary.opacity(0.5), in: .circle)
                    .help("Close Tab" + AppSettings.shared.hint(.close))
                    .transition(.opacity)
                }
                Spacer()
            }
            .padding(.leading, 5)
        }
        .frame(height: 28)
        .frame(maxWidth: .infinity)
        // The selected tab is on glass, the others on a soft fill. Selecting another tab
        // fades the glass out of one and into the other, each in its place. (The glass is a
        // shape behind the tab, not an effect on the tab itself.)
        .background {
            ZStack {
                Capsule().fill(.primary.opacity(hovering ? 0.10 : 0.06))
                    .opacity(selected ? 0 : 1)
                if selected {
                    Capsule().fill(.clear)
                        .glassEffect(.regular.interactive(), in: .capsule)
                        .transition(.opacity)
                }
            }
        }
        .contentShape(.capsule)
        // A click selects at once. The double-click that renames is recognized alongside it:
        // asking for it first would hold every single click back until it's sure no second one comes.
        .onTapGesture { state.select(tab) }
        .simultaneousGesture(TapGesture(count: 2).onEnded { state.renaming = .init(tab: tab, place: .strip) })
        .onHover { h in withAnimation(.snappy(duration: 0.12)) { hovering = h } }
        .contextMenu { TabMenu(state: state, tab: tab, place: .strip) }
        .draggable(TabReference(id: tab.id)) { TabDragPicture(tab: tab) }
        .tabIconPicker(state: state, tab: tab, place: .strip, arrowEdge: .bottom)
    }
}

/// What a right-click on a tab offers.
struct TabMenu: View {
    let state: WindowState
    let tab: TabModel
    /// Where the menu was opened: the name field comes up there.
    let place: WindowState.Renaming.Place

    var body: some View {
        Button("Rename Tab…") { state.renaming = .init(tab: tab, place: place) }
        if tab.customName?.isEmpty == false {
            Button("Use Automatic Name") { tab.customName = nil }
        }
        Button("Choose Icon…") { state.pickingIcon = .init(tab: tab, place: place) }
        if tab.icon != nil {
            Button("Remove Icon") { tab.icon = nil }
        }
        Divider()
        Button("Close Tab", role: .destructive) { state.requestClose(tab) }
    }
}

/// An inline text field for renaming a tab. Return saves, Escape cancels, and so does
/// anything that takes the keyboard elsewhere (it saves). While it is there the window's
/// keyboard is its (`WindowState.editingTabName`); when it is done the pane's view whose
/// turn it is takes the keyboard back.
struct RenameField: View {
    let state: WindowState
    let initial: String
    let placeholder: String
    var alignment: NSTextAlignment = .center
    /// The new name, or nil when it was cancelled. Told once.
    let done: (String?) -> Void
    /// What is in the field now: the field is as wide as it.
    @State private var typed: String?

    var body: some View {
        NameField(initial: initial, placeholder: placeholder, alignment: alignment, shown: typed ?? initial,
                  changed: { typed = $0 }) { name in
            state.editingTabName = false
            done(name)
        }
        .onAppear { state.editingTabName = true }
        // (Also when the field goes without being finished: its tab was closed.)
        .onDisappear { state.editingTabName = false }
    }
}

/// The field itself: an AppKit one, which takes the keyboard when it comes into the window,
/// the way the pane's views do (see `NSView.takeKeyboard`).
private struct NameField: NSViewRepresentable {
    let initial: String
    let placeholder: String
    let alignment: NSTextAlignment
    /// What the field holds now, as its owner last heard: the field is sized for it.
    let shown: String
    let changed: (String) -> Void
    let finish: (String?) -> Void

    static let font = NSFont.systemFont(ofSize: 12, weight: .semibold)

    final class Field: NSTextField {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            takeKeyboard()
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var finish: (String?) -> Void
        var changed: (String) -> Void = { _ in }
        /// Return also ends the editing, and so does the field going away: told once.
        private var finished = false

        init(finish: @escaping (String?) -> Void) { self.finish = finish }

        /// What is typed changes how wide the field is: its owner hears of it.
        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSTextField { changed(field.stringValue) }
        }

        private func end(_ name: String?) {
            guard !finished else { return }
            finished = true
            finish(name)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            switch command {
            case #selector(NSResponder.insertNewline(_:)): end(control.stringValue)
            case #selector(NSResponder.cancelOperation(_:)): end(nil)
            default: return false
            }
            return true
        }

        /// The keyboard went elsewhere (a click into the pane, another tab).
        func controlTextDidEndEditing(_ notification: Notification) {
            end((notification.object as? NSTextField)?.stringValue)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(finish: finish) }

    func makeNSView(context: Context) -> Field {
        let view = Field(string: initial)
        view.placeholderString = placeholder
        view.alignment = alignment
        view.isBordered = false
        view.drawsBackground = false
        view.focusRingType = .none
        view.font = Self.font
        view.lineBreakMode = .byTruncatingTail
        view.cell?.isScrollable = true
        view.delegate = context.coordinator
        context.coordinator.changed = changed
        return view
    }

    func updateNSView(_ view: Field, context: Context) {
        context.coordinator.finish = finish
        context.coordinator.changed = changed
    }

    /// As wide as what is typed (and no wider than there is room): what is beside the
    /// field, a tab's icon, stays beside it.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: Field, context: Context) -> CGSize? {
        let text = ((shown.isEmpty ? placeholder : shown) as NSString).size(withAttributes: [.font: Self.font]).width.rounded(.up) + 10
        let width = min(max(text, 36), proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? .infinity)
        return CGSize(width: width, height: view.intrinsicContentSize.height)
    }
}

/// The window's tabs, grouped by the host they run on.
struct TabsSidebar: View {
    @Bindable var state: WindowState
    @Namespace private var rows

    var body: some View {
        List(selection: $state.sidebarSelection) {
            ForEach(state.sections, id: \.host.id) { section in
                Section {
                    ForEach(section.tabs) { tab in
                        TabRow(state: state, tab: tab)
                            // The row's slot is the whole row, edge to edge with the next: a
                            // tab dragged anywhere over the rows is over one of them.
                            .modifier(TabSlot(tab: tab, state: state, place: .sidebar, namespace: rows, slotsInSight: nil))
                            // (Said of the row itself, where the list looks for it.)
                            .draggable(TabReference(id: tab.id)) { TabDragPicture(tab: tab) }
                            .listRowInsets(EdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8))
                            .tag(tab)
                    }
                } header: {
                    HostHeader(state: state, host: section.host)
                }
            }
        }
        .listStyle(.sidebar)
        // A tab dropped on the sidebar's empty room joins this window's tabs.
        .dropDestination(for: TabReference.self) { dropped, _ in
            guard let first = dropped.first else { return false }
            state.drop(first.id, beside: nil)
            return true
        }
        // A right click on the sidebar itself (a tab has its own menu).
        .contextMenu {
            Button("New Tab") { state.newTab() }
            Button("New Tab on…") { state.pickingHost = true }
        }
        .safeAreaInset(edge: .bottom) {
            HostsMenu(state: state)
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
        }
    }
}

/// A host group's header: where these tabs run, plus a new-tab button.
struct HostHeader: View {
    let state: WindowState
    let host: HostModel
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: host.symbol)
            Text(host.title).lineLimit(1)
            Spacer(minLength: 8)
            Button {
                state.newTab(on: host)
            } label: {
                Image(systemName: "plus").frame(width: 20, height: 20).contentShape(Rectangle())
            }
            .help("New Tab on \(host.title)")
            .buttonStyle(.plain)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.secondary)
            .opacity(hovering ? 1 : 0)
        }
        .padding(.trailing, 4)
        .contentShape(Rectangle())
        .onHover { h in withAnimation(.snappy(duration: 0.12)) { hovering = h } }
        .contextMenu {
            Button("New Tab") { state.newTab(on: host) }
        }
    }
}

/// Open tabs and windows on other hosts, connect to one that is on no list, and add to the
/// list. (Hosts are removed in Settings.)
struct HostsMenu: View {
    let state: WindowState
    @Environment(AppModel.self) private var app
    @Environment(\.openWindow) private var openWindow

    /// What there is besides this Mac.
    private var summary: String {
        let others = app.hosts.filter { !$0.isLocal }.count
        // Short: the sidebar can be 200 points wide.
        return others == 0 ? "This Mac" : "This Mac + \(others) over ssh"
    }

    var body: some View {
        Menu {
            Section("New Tab On") {
                ForEach(app.hosts) { host in
                    Button(host.title, systemImage: host.symbol) { state.newTab(on: host) }
                }
            }
            Menu("New Window On") {
                ForEach(app.hosts) { host in
                    Button(host.title, systemImage: host.symbol) {
                        openWindow(id: WindowID.main, value: WindowRequest(host: host.id))
                    }
                }
            }
            Divider()
            Button("Connect Once…", systemImage: "network") { state.present(.connect(ConnectRequest())) }
            Button("Add Host…", systemImage: "plus") { state.present(.addHost) }
        } label: {
            HStack(spacing: 9) {
                Image(systemName: "server.rack")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tint)
                    .frame(width: 26, height: 26)
                    .background(.tint.opacity(0.16), in: .circle)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Hosts")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.primary)
                    Text(summary)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.leading, 7)
            .padding(.trailing, 11)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity)
            .contentShape(.rect(cornerRadius: 14))
            .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 14))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .help("Open tabs and windows on other machines, over ssh")
    }
}

/// Asks, before a host whose ssh config entry Swiftty wrote is removed, whether the entry
/// goes too. (A host whose entry is the person's own is removed without a question: its
/// entry always stays.)
struct HostRemoval: ViewModifier {
    @Binding var host: HostModel?
    @Environment(AppModel.self) private var app
    @State private var problem: String?

    func body(content: Content) -> some View {
        content
            .confirmationDialog("Remove “\(host?.name ?? "")”?", isPresented: asking, titleVisibility: .visible, presenting: host) { host in
                Button("Remove and Delete Its ssh Entry", role: .destructive) { removeWithEntry(host) }
                Button("Remove, Keep Its ssh Entry") { app.removeHost(host.name) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Swiftty wrote this host's entry into your ssh config (~/.ssh/\(SSHConfig.ownFileName)). Deleting it also deletes the key Swiftty made for the host, if it made one. With the entry kept, ssh still knows the host by its name, and Add Host offers it again.")
            }
            .alert("The ssh entry couldn't be deleted", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } }), presenting: problem) { _ in
                Button("OK") {}
            } message: { problem in
                Text(problem)
            }
    }

    private func removeWithEntry(_ host: HostModel) {
        do {
            try app.removeHostAndEntry(host.name)
        } catch {
            problem = error.message
        }
    }

    private var asking: Binding<Bool> {
        Binding(get: { host != nil }, set: { if !$0 { host = nil } })
    }
}

extension View {
    /// Shows the question about a host's ssh config entry while `host` is set.
    func hostRemoval(_ host: Binding<HostModel?>) -> some View { modifier(HostRemoval(host: host)) }
}

/// One tab in the sidebar: its title, folder, and a close button on hover.
struct TabRow: View {
    let state: WindowState
    let tab: TabModel
    @State private var hovering = false

    private var renaming: Bool { state.renaming == .init(tab: tab, place: .sidebar) }

    var body: some View {
        let title = tab.title
        let path = tab.path
        HStack(spacing: 8) {
            Group {
                if tab.isBusy {
                    ProgressView().controlSize(.mini)
                } else {
                    if let icon = tab.icon {
                        Image(systemName: icon).symbolVariant(.fill).foregroundStyle(.secondary)
                    } else {
                        Image(systemName: "terminal").foregroundStyle(.secondary)
                    }
                }
            }
            .frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                if renaming {
                    RenameField(state: state, initial: tab.customName ?? "", placeholder: title, alignment: .left) { name in
                        state.renaming = nil
                        if let name { tab.customName = name }
                    }
                } else {
                    Text(title).lineLimit(1)
                }
                if !path.isEmpty, path != title {
                    Text(path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                }
            }
            Spacer(minLength: 4)
            if hovering && !renaming {
                Button {
                    state.requestClose(tab)
                } label: {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .semibold))
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Close Tab" + AppSettings.shared.hint(.close))
                .transition(.opacity)
            }
        }
        .onHover { h in withAnimation(.snappy(duration: 0.12)) { hovering = h } }
        .contextMenu { TabMenu(state: state, tab: tab, place: .sidebar) }
        .padding(.vertical, 5)
        .tabIconPicker(state: state, tab: tab, place: .sidebar, arrowEdge: .trailing)
    }
}

/// The bar along the top of a window's detail: the tabs, and in full screen the window's own
/// sidebar button. It is the window's own (not the system's toolbar), so its tabs are
/// ordinary views: they take the room there is, and a right click on one is its own.
struct WindowBar: View {
    let state: WindowState
    @Binding var sidebar: NavigationSplitViewVisibility
    let showsTabs: Bool
    /// How far the bar's left end is from the window's.
    @State private var leading: CGFloat = WindowBar.windowButtons

    /// The bar's height: the tabs with room above and below them. (The room above is what
    /// puts the tabs level with the window's buttons, which the system places.)
    static let height: CGFloat = 52
    /// The room the window's close, minimize and zoom buttons and the sidebar's button take
    /// at the bar's left end while the sidebar isn't there to be under them.
    static let windowButtons: CGFloat = 142
    /// The room at either end of the bar.
    static let padding: CGFloat = 12
    /// The room between what is in the bar.
    static let spacing: CGFloat = 8

    var body: some View {
        TitleBarContent {
            HStack(spacing: Self.spacing) {
                if state.isFullScreen {
                    // No window buttons in full screen, and the system's sidebar button is
                    // away with its toolbar: the window's own is here, at the bar's left end
                    // whether the sidebar is open or not, so it goes with the bar as the
                    // sidebar comes and goes.
                    SidebarButton(sidebar: $sidebar)
                } else {
                    // The window's buttons are over the bar's left end while the sidebar isn't
                    // under them: the tabs keep clear of them, by as much as the bar reaches
                    // under them (which follows the sidebar on its way in or out).
                    Color.clear.frame(width: max(0, Self.windowButtons - leading - Self.padding - Self.spacing))
                }
                if showsTabs {
                    TabStrip(state: state, height: Self.height)
                } else {
                    Spacer()
                }
            }
            .padding(.horizontal, Self.padding)
            .frame(height: Self.height)
            .background { DragArea() }
        }
        .background(.bar)
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minX } action: { leading = $0 }
        // A tab dropped on the bar's empty room joins this window's tabs.
        .dropDestination(for: TabReference.self) { dropped, _ in
            guard let first = dropped.first else { return false }
            state.drop(first.id, beside: nil)
            return true
        }
    }

    /// The bar's empty room moves the window, as a title bar does.
    struct DragArea: View {
        var body: some View {
            Color.clear
                .contentShape(.rect)
                .gesture(WindowDragGesture())
                // (What a double click on a title bar does.)
                .onTapGesture(count: 2) { NSApp.sendAction(#selector(NSWindow.performZoom(_:)), to: nil, from: nil) }
                .allowsWindowActivationEvents(true)
        }
    }
}

/// Shows or hides the window's sidebar: the window's own button for it, there in full screen,
/// where the system's is away with its toolbar.
struct SidebarButton: View {
    @Binding var sidebar: NavigationSplitViewVisibility

    private var isClosed: Bool { sidebar == .detailOnly }

    /// As large as the system's own button in the toolbar, whose place it takes.
    static let size: CGFloat = 36
    /// How far it is from the sidebar's edge, as the system's is.
    static let inset: CGFloat = 8

    var body: some View {
        Button {
            withAnimation { sidebar = isClosed ? .all : .detailOnly }
        } label: {
            Image(systemName: "sidebar.left").font(.system(size: 15, weight: .medium)).frame(width: Self.size, height: Self.size)
                // (The whole circle takes the click, not only the picture in it.)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .help(isClosed ? "Show Sidebar" : "Hide Sidebar")
    }
}

/// A tab as it is dragged: which one it is. The tab itself stays in the app, and whatever it
/// is dropped on looks it up.
struct TabReference: Codable, Transferable {
    var id: UUID

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .swifttyTab)
    }
}

extension UTType {
    /// A Swiftty tab being dragged (declared in the app's Info.plist).
    static let swifttyTab = UTType(exportedAs: "io.github.honzakubita.swiftty.tab")
}

/// What follows the pointer while a tab is dragged, from the strip or from the sidebar.
/// (Plain, not glass: glass isn't drawn in a drag's picture.)
struct TabDragPicture: View {
    let tab: TabModel

    var body: some View {
        Label(tab.title, systemImage: tab.icon ?? "terminal")
            .font(.system(size: 12, weight: .semibold))
            .padding(.horizontal, 14).padding(.vertical, 7)
            .background(.regularMaterial, in: .capsule)
            .overlay { Capsule().strokeBorder(.separator) }
    }
}

/// A tab's slot among the tabs: the room that is its, edge to edge with the next tab's. In
/// the strip that is the tab with half the space between tabs on either side and the
/// strip's whole height; in the sidebar, the tab's whole row. A tab dragged over the slot is
/// shown where it would go: a line before this tab or after it, by which half of the slot
/// the pointer is over.
struct TabSlot: ViewModifier {
    let tab: TabModel
    let state: WindowState
    let place: WindowState.Renaming.Place
    /// The tabs' own, shared by all of them: the line is one thing that goes from place to place.
    let namespace: Namespace.ID
    /// In the strip: how many slots share its width. Nil in the sidebar, where a slot is a row.
    let slotsInSight: Int?
    /// How long the slot is along the way the tabs run: a drag over its first half is "before".
    @State private var length: CGFloat = 0
    @Environment(\.defaultMinListRowHeight) private var rowHeight

    /// The tabs are one above the other here.
    private var isUpright: Bool { slotsInSight == nil }

    /// The line is to be drawn before this tab, or after it.
    private func isInsertion(after: Bool) -> Bool {
        state.insertion == WindowState.Insertion(tab: tab, after: after, place: place)
    }

    /// The line that shows where the dragged tab would go: one line for all the tabs,
    /// which moves from place to place. It is on the edge two slots share.
    private func line(after: Bool) -> some View {
        Capsule()
            .fill(.tint)
            .frame(width: isUpright ? nil : 3, height: isUpright ? 3 : 22)
            .padding(.horizontal, isUpright ? 4 : 0)
            .offset(x: isUpright ? 0 : (after ? 1.5 : -1.5), y: isUpright ? (after ? 1.5 : -1.5) : 0)
            .matchedGeometryEffect(id: "insertion line", in: namespace)
            .transition(.opacity)
            .allowsHitTesting(false)
    }

    @ViewBuilder private func slot(_ content: Content) -> some View {
        if let slotsInSight {
            content
                .padding(.horizontal, TabStrip.spacing / 2)
                .frame(maxHeight: .infinity)
                // An equal share of the strip's width, which the strip itself gives.
                .containerRelativeFrame(.horizontal, count: slotsInSight, span: 1, spacing: 0)
        } else {
            // As tall as the list makes a row at the least: the slot is the row, from edge to edge.
            content.frame(maxWidth: .infinity, minHeight: rowHeight, alignment: .leading)
        }
    }

    func body(content: Content) -> some View {
        slot(content)
            .onGeometryChange(for: CGFloat.self) { isUpright ? $0.size.height : $0.size.width } action: { length = $0 }
            .overlay(alignment: isUpright ? .top : .leading) {
                if isInsertion(after: false) { line(after: false) }
            }
            .overlay(alignment: isUpright ? .bottom : .trailing) {
                if isInsertion(after: true) { line(after: true) }
            }
            .onDrop(of: [.swifttyTab], delegate: Target(tab: tab, state: state, place: place, isUpright: isUpright, length: length))
    }

    /// A tab dragged over this one, and dropped beside it.
    private struct Target: DropDelegate {
        let tab: TabModel
        let state: WindowState
        let place: WindowState.Renaming.Place
        let isUpright: Bool
        let length: CGFloat

        private func isAfter(_ info: DropInfo) -> Bool {
            (isUpright ? info.location.y : info.location.x) > length / 2
        }

        private func point(_ info: DropInfo) {
            let insertion = state.insertion(beside: tab, after: isAfter(info), place: place)
            if state.insertion != insertion { state.insertion = insertion }
        }

        func validateDrop(info: DropInfo) -> Bool { info.hasItemsConforming(to: [.swifttyTab]) }

        func dropEntered(info: DropInfo) { point(info) }

        func dropUpdated(info: DropInfo) -> DropProposal? {
            point(info)
            return DropProposal(operation: .move)
        }

        func dropExited(info: DropInfo) {
            // (Unless the pointer is over the next tab by now, which has said so.)
            let own = [state.insertion(beside: tab, after: false, place: place), state.insertion(beside: tab, after: true, place: place)]
            if let shown = state.insertion, own.contains(shown) { state.insertion = nil }
        }

        func performDrop(info: DropInfo) -> Bool {
            let after = isAfter(info)
            guard let provider = info.itemProviders(for: [.swifttyTab]).first else {
                state.insertion = nil
                return false
            }
            _ = provider.loadTransferable(type: TabReference.self) { result in
                Task { @MainActor in
                    if case .success(let dropped) = result {
                        state.drop(dropped.id, beside: tab, after: after)
                    } else {
                        state.insertion = nil
                    }
                }
            }
            return true
        }
    }
}

/// What the window shows where its title bar is, as a view of its own that says a press in
/// it doesn't move the window. In the title bar's room a window is moved by any press on a
/// view that allows it, and SwiftUI's views all do: a tab couldn't be dragged, and a press
/// on a button dragged the window. Here only the bar's empty room moves the window, by the
/// gesture made for that (`WindowBar.DragArea`).
struct TitleBarContent<Content: View>: NSViewRepresentable {
    @ViewBuilder let content: Content

    final class Host: NSHostingView<Content> {
        override var mouseDownCanMoveWindow: Bool { false }

        // The window isn't moved by its title bar: there, the system moves a window before
        // the app hears of the press, and a tab could never be dragged. The bar's empty
        // room moves the window itself (`WindowBar.DragArea`).
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.isMovable = false
        }
    }

    func makeNSView(context: Context) -> Host {
        let host = Host(rootView: content)
        // Its size is the one it is given here: it doesn't size the window.
        host.sizingOptions = []
        // It is laid out where it is put, title bar or not: what is around it has seen to that.
        host.safeAreaRegions = []
        return host
    }

    func updateNSView(_ host: Host, context: Context) {
        host.rootView = content
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView host: Host, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite else { return nil }
        return CGSize(width: width, height: WindowBar.height)
    }
}

/// Hears the window it is in go into full screen and come out of it. (SwiftUI has no word
/// for that: a view in the window listens to what the window says.)
struct FullScreenObserver: NSViewRepresentable {
    /// Called with whether the window is in full screen: once the view is in a window, and
    /// at every change after.
    let onChange: (Bool) -> Void

    final class Listener: NSView {
        var onChange: ((Bool) -> Void)?
        private var observations: [NSObjectProtocol] = []

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            observations.forEach(NotificationCenter.default.removeObserver)
            observations = []
            guard let newWindow else { return }
            // (At the start of the way in and out, so the window's contents change along with it.)
            let changes = [(NSWindow.willEnterFullScreenNotification, true), (NSWindow.willExitFullScreenNotification, false)]
            observations = changes.map { name, isFullScreen in
                NotificationCenter.default.addObserver(forName: name, object: newWindow, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.onChange?(isFullScreen) }
                }
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { onChange?(window.styleMask.contains(.fullScreen)) }
        }
    }

    func makeNSView(context: Context) -> Listener {
        let listener = Listener()
        listener.onChange = onChange
        return listener
    }

    func updateNSView(_ listener: Listener, context: Context) {
        listener.onChange = onChange
    }
}
