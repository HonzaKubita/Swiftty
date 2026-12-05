import AppKit
import SwiftUI

/// One Swiftty window: tabs in the toolbar (Safari style) and in the sidebar, grouped by
/// the host they run on.
struct TerminalWindowView: View {
    @Environment(AppModel.self) private var app
    @State private var state: WindowState?
    @State private var nsWindow: NSWindow?
    @State private var addingHost = false
    @State private var detailWidth: CGFloat = 800
    @State private var showingWelcome = false
    @State private var startupFile: StartupFile?
    /// The version whose notes the What's New sheet shows.
    @State private var whatsNew: String?
    /// The startup file's sheet is the one-time offer, not something the person asked for.
    @State private var offeringStartupFile = false
    @State private var sidebar: NavigationSplitViewVisibility = {
        #if DEBUG
        // SWIFTTY_DEBUG_SIDEBAR=hidden: start with the sidebar collapsed.
        if ProcessInfo.processInfo.environment["SWIFTTY_DEBUG_SIDEBAR"] == "hidden" { return .detailOnly }
        #endif
        return .all
    }()

    /// The width the tab strip may take in the toolbar. With the sidebar collapsed, the
    /// window's buttons and the sidebar button sit in the same toolbar and need their room:
    /// a strip wider than what is left gets moved into the toolbar's overflow menu whole.
    private var tabStripWidth: CGFloat {
        #if DEBUG
        if let reserve = ProcessInfo.processInfo.environment["SWIFTTY_DEBUG_STRIP_RESERVE"].flatMap(Double.init) {
            return max(300, detailWidth - 48 - (sidebar == .detailOnly ? reserve : 0))
        }
        #endif
        return max(300, detailWidth - 48 - (sidebar == .detailOnly ? 140 : 0))
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $sidebar) {
            if let state {
                TabsSidebar(state: state, addingHost: $addingHost)
                    .navigationSplitViewColumnWidth(min: 200, ideal: 230, max: 320)
            }
        } detail: {
            detail
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { detailWidth = $0 }
                .toolbar {
                    if let state, !state.tabs.isEmpty {
                        ToolbarItem(placement: .principal) {
                            TabStrip(state: state, width: tabStripWidth)
                        }
                        .sharedBackgroundVisibility(.hidden)
                    }
                }
        }
        .navigationTitle(state?.selectedTab?.title ?? "Swiftty")
        .toolbar(removing: .title)
        .hostPicker(state)
        .closeConfirmation(state)
        .sheet(isPresented: $addingHost) { AddHostSheet() }
        .sheet(isPresented: $showingWelcome) { OnboardingView() }
        .sheet(item: $startupFile) { StartupFileSheet(file: $0, dismissTitle: offeringStartupFile ? "Not Now" : "Cancel") }
        .sheet(isPresented: Binding(get: { whatsNew != nil }, set: { if !$0 { whatsNew = nil } }), onDismiss: offerStartupFile) {
            WhatsNewView(notes: .carried, version: whatsNew ?? ReleaseNotes.current)
        }
        .onReceive(NotificationCenter.default.publisher(for: .showWhatsNew)) { _ in
            if nsWindow?.isKeyWindow == true || app.normalWindowCount <= 1 { whatsNew = ReleaseNotes.current }
        }
        .onReceive(NotificationCenter.default.publisher(for: .showStartupFile)) { _ in
            guard nsWindow?.isKeyWindow == true, let pane = state?.selectedTab?.pane else { return }
            offeringStartupFile = false
            startupFile = StartupFile(pane: pane)
        }
        .onReceive(NotificationCenter.default.publisher(for: .showWelcome)) { _ in
            if nsWindow?.isKeyWindow == true || app.normalWindowCount <= 1 { showingWelcome = true }
        }
        .background(WindowAccessor { window in
            nsWindow = window
            window.tabbingMode = .disallowed
            register()
        })
        .focusedSceneValue(\.windowState, state)
        .onAppear {
            if state == nil {
                let state = WindowState(app: app)
                var first = app.hostForNextWindow ?? app.local
                #if DEBUG
                // SWIFTTY_DEBUG_HOST=<ssh destination>: the first window opens there.
                if let destination = ProcessInfo.processInfo.environment["SWIFTTY_DEBUG_HOST"], app.normalWindowCount == 0 {
                    first = app.host("ssh:" + destination) ?? HostModel(name: destination, destination: destination, source: .added)
                }
                #endif
                state.newTab(on: first)
                app.hostForNextWindow = nil
                self.state = state
            }
            register()
            if !app.settings.onboardingDone, app.normalWindowCount <= 1 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { showingWelcome = true }
            } else if let unseen = ReleaseNotes.carried.unseen(current: ReleaseNotes.current, seen: app.settings.notesSeenFor) {
                // The app was updated: say what changed, once. (Then the startup file, if that is due too.)
                app.settings.notesSeenFor = ReleaseNotes.current
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { whatsNew = unseen.number }
            } else {
                if app.settings.onboardingDone { app.settings.notesSeenFor = ReleaseNotes.current }
                offerStartupFile()
            }
        }
        .onChange(of: state?.isEmpty) { if state?.isEmpty == true { nsWindow?.close() } }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { note in
            if let w = note.object as? NSWindow, w === nsWindow { app.windowClosed(w) }
        }
    }

    /// Someone who used Swiftty while it still read zsh's startup files: offer, once, to
    /// bring that setup over.
    private func offerStartupFile() {
        guard app.settings.onboardingDone, !app.settings.startupFileOffered else { return }
        app.settings.startupFileOffered = true
        guard StartupFile.missingHere else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            offeringStartupFile = true
            startupFile = StartupFile()
        }
    }

    private func register() {
        guard let nsWindow, let state else { return }
        app.register(nsWindow, state: state)
    }

    @ViewBuilder private var detail: some View {
        if let tab = state?.selectedTab {
            PaneView(pane: tab.pane, isFocused: true)
                .id(tab.id)
                .transition(.opacity)
        } else {
            Color(nsColor: .textBackgroundColor)
        }
    }
}

extension FocusedValues {
    @Entry var windowState: WindowState?
}

extension View {
    /// Asks before closing a tab that still has a command running.
    func closeConfirmation(_ state: WindowState?) -> some View {
        confirmationDialog(
            "Close “\(state?.closing?.title ?? "")”?",
            isPresented: Binding(get: { state?.closing != nil }, set: { if !$0 { state?.closing = nil } }),
            titleVisibility: .visible,
            presenting: state?.closing
        ) { tab in
            Button("Close Tab", role: .destructive) { state?.close(tab) }
            Button("Cancel", role: .cancel) { state?.closing = nil }
        } message: { _ in
            Text("A command is still running in it. Closing the tab ends it.")
        }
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
                    RenameField(initial: tab.customName ?? "", placeholder: tab.title) { name in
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

/// An inline text field for renaming a tab. Return saves, Escape cancels.
struct RenameField: View {
    let initial: String
    let placeholder: String
    let done: (String?) -> Void
    @State private var text = ""
    @State private var finished = false
    @FocusState private var focused: Bool

    var body: some View {
        TextField(placeholder, text: $text)
            .textFieldStyle(.plain)
            .font(.system(size: 12, weight: .semibold))
            .multilineTextAlignment(.center)
            .focused($focused)
            .onAppear { text = initial; focused = true }
            .onSubmit { finish(text) }
            .onExitCommand { finish(nil) }
            .onChange(of: focused) { if !focused { finish(text) } }
    }

    /// Return also takes focus away: report once.
    private func finish(_ name: String?) {
        guard !finished else { return }
        finished = true
        done(name)
    }
}

/// The window's tabs, grouped by the host they run on.
struct TabsSidebar: View {
    let state: WindowState
    @Binding var addingHost: Bool

    var body: some View {
        List(selection: Binding<TabModel.ID?>(
            get: { state.selectedTab?.id },
            set: { id in if let tab = state.tabs.first(where: { $0.id == id }) { state.selectedTab = tab } })
        ) {
            ForEach(state.sections, id: \.host.id) { section in
                Section {
                    ForEach(section.tabs) { tab in
                        TabRow(state: state, tab: tab).tag(tab.id)
                    }
                } header: {
                    HostHeader(state: state, host: section.host)
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom) {
            HostsMenu(state: state, addingHost: $addingHost)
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
    @Binding var addingHost: Bool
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
                        app.hostForNextWindow = host
                        openWindow(id: "main")
                    }
                }
            }
            Divider()
            Button("Add Host…", systemImage: "plus") { addingHost = true }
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
                    RenameField(initial: tab.customName ?? "", placeholder: title) { name in
                        renaming = false
                        if let name { tab.customName = name }
                    }
                    .multilineTextAlignment(.leading)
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

/// Hands the hosting NSWindow to SwiftUI code.
struct WindowAccessor: NSViewRepresentable {
    let onWindow: (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView {
        let v = AccessorView()
        v.onWindow = onWindow
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    final class AccessorView: NSView {
        var onWindow: ((NSWindow) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { onWindow?(window) }
        }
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

extension Notification.Name {
    static let showWelcome = Notification.Name("SwifttyShowWelcome")
}
