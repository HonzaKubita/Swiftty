import AppKit
import SwiftUI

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
    @State private var detailWidth: CGFloat = 800
    @State private var sidebar = NavigationSplitViewVisibility.all

    /// The width the tab strip may take in the toolbar. With the sidebar collapsed, the
    /// window's buttons and the sidebar button sit in the same toolbar and need their room:
    /// a strip wider than what is left gets moved into the toolbar's overflow menu whole.
    private var tabStripWidth: CGFloat {
        max(300, detailWidth - 48 - (sidebar == .detailOnly ? 140 : 0))
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $sidebar) {
            TabsSidebar(state: state)
                .navigationSplitViewColumnWidth(min: 200, ideal: 230, max: 320)
        } detail: {
            detail
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { detailWidth = $0 }
                .toolbar {
                    if !state.tabs.isEmpty {
                        ToolbarItem(placement: .principal) {
                            TabStrip(state: state, width: tabStripWidth)
                        }
                        .sharedBackgroundVisibility(.hidden)
                    }
                }
        }
        .navigationTitle(state.selectedTab?.title ?? "Swiftty")
        .toolbar(removing: .title)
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
                AddHostSheet()
            }
        }
    }

    @ViewBuilder private var detail: some View {
        if let tab = state.selectedTab {
            PaneView(pane: tab.pane, window: state)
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
    /// The width the strip may use (tabs share it equally, like Safari's).
    let width: CGFloat
    @Namespace private var glass

    var body: some View {
        let count = max(state.tabs.count, 1)
        let spacing: CGFloat = 6
        let plus: CGFloat = 28 + spacing
        let tabWidth = max(110, (width - plus - CGFloat(count - 1) * spacing) / CGFloat(count))
        let stripWidth = min(width - plus, CGFloat(count) * tabWidth + CGFloat(count - 1) * spacing)
        HStack(spacing: spacing) {
            ScrollView(.horizontal) {
                GlassEffectContainer(spacing: spacing) {
                    HStack(spacing: spacing) {
                        ForEach(state.tabs) { tab in
                            TabChip(state: state, tab: tab, selected: tab == state.selectedTab, namespace: glass)
                                .frame(width: tabWidth)
                        }
                    }
                }
            }
            .scrollIndicators(.never)
            .frame(width: stripWidth)

            Button {
                state.newTab()
            } label: {
                Image(systemName: "plus").font(.system(size: 12, weight: .medium)).frame(width: 28, height: 28)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .circle)
            .help("New Tab (⌘T)")
        }
        .frame(width: width, height: 30, alignment: .leading)
        .animation(.spring(duration: 0.3, bounce: 0.15), value: state.selectedTab)
        .animation(.spring(duration: 0.3, bounce: 0.15), value: state.tabs)
    }
}

struct TabChip: View {
    let state: WindowState
    let tab: TabModel
    let selected: Bool
    let namespace: Namespace.ID
    @State private var hovering = false
    @State private var renaming = false

    var body: some View {
        ZStack {
            HStack(spacing: 5) {
                if tab.isBusy { ProgressView().controlSize(.mini) }
                if !tab.host.isLocal {
                    Image(systemName: "server.rack").font(.system(size: 9)).foregroundStyle(.secondary).help(tab.host.name)
                }
                if renaming {
                    RenameField(state: state, initial: tab.customName ?? "", placeholder: tab.title) { name in
                        renaming = false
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
                    .help("Close Tab (⌘W)")
                    .transition(.opacity)
                }
                Spacer()
            }
            .padding(.leading, 5)
        }
        .frame(height: 28)
        .frame(maxWidth: .infinity)
        .background {
            if !selected {
                Capsule().fill(.primary.opacity(hovering ? 0.10 : 0.06))
            }
        }
        .contentShape(.capsule)
        .glassEffect(selected ? .regular.interactive() : .identity, in: .capsule)
        .glassEffectID(tab.id, in: namespace)
        // A click selects at once. The double-click that renames is recognized alongside it:
        // asking for it first would hold every single click back until it's sure no second one comes.
        .onTapGesture { state.select(tab) }
        .simultaneousGesture(TapGesture(count: 2).onEnded { renaming = true })
        .onHover { h in withAnimation(.snappy(duration: 0.12)) { hovering = h } }
        .contextMenu { TabMenu(state: state, tab: tab, renaming: $renaming) }
    }
}

/// What a right-click on a tab offers.
struct TabMenu: View {
    let state: WindowState
    let tab: TabModel
    @Binding var renaming: Bool

    var body: some View {
        Button("Rename Tab…") { renaming = true }
        if tab.customName?.isEmpty == false {
            Button("Use Automatic Name") { tab.customName = nil }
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

    var body: some View {
        NameField(initial: initial, placeholder: placeholder, alignment: alignment) { name in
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
    let finish: (String?) -> Void

    final class Field: NSTextField {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            takeKeyboard()
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var finish: (String?) -> Void
        /// Return also ends the editing, and so does the field going away: told once.
        private var finished = false

        init(finish: @escaping (String?) -> Void) { self.finish = finish }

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
        view.font = .systemFont(ofSize: 12, weight: .semibold)
        view.lineBreakMode = .byTruncatingTail
        view.cell?.isScrollable = true
        view.delegate = context.coordinator
        return view
    }

    func updateNSView(_ view: Field, context: Context) {
        context.coordinator.finish = finish
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: Field, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite else { return nil }
        return CGSize(width: width, height: view.intrinsicContentSize.height)
    }
}

/// The window's tabs, grouped by the host they run on.
struct TabsSidebar: View {
    @Bindable var state: WindowState

    var body: some View {
        List(selection: $state.sidebarSelection) {
            ForEach(state.sections, id: \.host.id) { section in
                Section {
                    ForEach(section.tabs) { tab in
                        TabRow(state: state, tab: tab).tag(tab)
                    }
                } header: {
                    HostHeader(state: state, host: section.host)
                }
            }
        }
        .listStyle(.sidebar)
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

/// Open tabs and windows on other hosts, and manage the host list.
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
            Button("Add Host…", systemImage: "plus") { state.present(.addHost) }
            ForEach(app.hosts.filter { $0.source == .added }) { host in
                Button("Remove \(host.name)", systemImage: "trash", role: .destructive) { app.removeHost(host) }
            }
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

/// One tab in the sidebar: its title, folder, and a close button on hover.
struct TabRow: View {
    let state: WindowState
    let tab: TabModel
    @State private var hovering = false
    @State private var renaming = false

    var body: some View {
        let title = tab.title
        let path = tab.path
        HStack(spacing: 8) {
            Group {
                if tab.isBusy {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: "terminal").foregroundStyle(.secondary)
                }
            }
            .frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                if renaming {
                    RenameField(state: state, initial: tab.customName ?? "", placeholder: title, alignment: .left) { name in
                        renaming = false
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
                .help("Close Tab (⌘W)")
                .transition(.opacity)
            }
        }
        .onHover { h in withAnimation(.snappy(duration: 0.12)) { hovering = h } }
        .contextMenu { TabMenu(state: state, tab: tab, renaming: $renaming) }
    }
}

/// Add a machine to open tabs on. ssh does the connecting, with the person's keys and config.
struct AddHostSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var destination = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Add Host", systemImage: "server.rack").font(.title2.weight(.semibold))
            Text("Tabs on another machine run over ssh, with your keys and ssh config. Nothing needs installing there: Swiftty sets up its prompt and command blocks when a tab opens.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Form {
                TextField("Connect to", text: $destination, prompt: Text("you@devbox"))
                TextField("Name", text: $name, prompt: Text(destination.isEmpty ? "devbox" : destination))
            }
            .formStyle(.grouped)
            Text("Hosts in **~/.ssh/config** are listed already; they don't need adding.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let error {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red).font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add Host") { add() }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(destination.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(24)
        .frame(width: 480)
    }

    private func add() {
        do {
            try app.addHost(name: name.trimmingCharacters(in: .whitespaces),
                            destination: destination.trimmingCharacters(in: .whitespaces))
            dismiss()
        } catch {
            self.error = (error as? AppModel.HostError)?.message ?? String(describing: error)
        }
    }
}
