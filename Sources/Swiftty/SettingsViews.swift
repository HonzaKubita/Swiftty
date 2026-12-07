import AppKit
import Carbon.HIToolbox
import SwiftUI

/// Swiftty → Settings… (⌘,).
struct SettingsView: View {
    enum Pane: Hashable {
        case general, quickTerminal, plugins, hosts
    }

    @State private var pane = Pane.general

    var body: some View {
        TabView(selection: $pane) {
            Tab("General", systemImage: "gearshape", value: Pane.general) { GeneralSettings() }
            Tab("Quick Terminal", systemImage: "rectangle.inset.filled.on.rectangle", value: Pane.quickTerminal) { QuickTerminalSettings() }
            Tab("Plugins", systemImage: "puzzlepiece.extension", value: Pane.plugins) { PluginsSettings() }
            Tab("Hosts", systemImage: "server.rack", value: Pane.hosts) { HostsSettings() }
        }
        .frame(width: 520)
        .scenePadding()
    }
}

struct GeneralSettings: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        @Bindable var settings = app.settings
        Form {
            Section("Keyboard") {
                Toggle("Use Option as Meta key", isOn: $settings.optionIsMeta)
                Text("Option+key sends Meta (Esc) sequences to programs, like most terminals. Turn it off to type special characters with Option.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Tabs") {
                Toggle("Ask before closing a tab with a running command", isOn: $settings.confirmCloseBusy)
                Toggle("Show the tabs along the top of the window", isOn: $settings.showTabBar)
            }
            if Updater.shared.isAvailable {
                Section("Updates") {
                    UpdateSettings()
                }
            }
            Section("Shell") {
                LabeledContent("Commands run by", value: "Swiftty's backend")
                Text("A small backend reads the command line and starts programs directly, on this Mac and, once installed, on your servers over ssh. Lines it doesn't understand (pipes, loops, your shell's functions) run in zsh or bash with the tab's folder and variables; ⌘Return runs any line that way.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(height: Updater.shared.isAvailable ? 460 : 340)
    }
}

struct QuickTerminalSettings: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        @Bindable var settings = app.settings
        Form {
            Section {
                Toggle("Enable the Quick Terminal", isOn: $settings.quickTerminalEnabled)
                LabeledContent("Hotkey") {
                    HotkeyRecorder(hotkey: $settings.hotkey) { recording in app.quick?.suspendHotkey(recording) }
                }
                .disabled(!settings.quickTerminalEnabled)
                if app.quick?.hotkeyRefused == true {
                    Label("macOS didn't let Swiftty have \(settings.hotkey.display): something else may be using it. Choose another shortcut.",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Toggle("Hide the Dock icon when no other window is open", isOn: $settings.hideDockWithoutWindows)
                    .disabled(!settings.quickTerminalEnabled)
            } footer: {
                Text("The hotkey shows a terminal full screen on the display under the pointer, from any app. Press it again to hide it; its tabs keep running until you quit Swiftty.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(height: 260)
    }
}

/// Click, then press a key combination with at least one modifier.
///
/// An AppKit control: recording a shortcut needs the key's hardware code, and needs to get
/// ⌘-combinations before the menu bar does, which a view that has the keyboard can and
/// SwiftUI's key handling can't.
struct HotkeyRecorder: NSViewRepresentable {
    @Binding var hotkey: Hotkey
    /// Recording began (true) or ended.
    var onRecording: (Bool) -> Void = { _ in }

    func makeNSView(context: Context) -> HotkeyRecorderButton { HotkeyRecorderButton() }

    func updateNSView(_ button: HotkeyRecorderButton, context: Context) {
        button.hotkey = hotkey
        button.onRecord = { hotkey = $0 }
        button.onRecording = onRecording
        button.isEnabled = context.environment.isEnabled
        // Switched off while it was recording (the Quick Terminal was turned off): that ends it.
        if !button.isEnabled { button.endRecording() }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView button: HotkeyRecorderButton, context: Context) -> CGSize? {
        let fitting = button.fittingSize
        return CGSize(width: max(120, fitting.width), height: fitting.height)
    }
}

/// The button behind `HotkeyRecorder`. A click gives it the keyboard and starts recording;
/// the next combination is the new hotkey. Escape, a second click, or the keyboard going
/// elsewhere ends the recording without one.
final class HotkeyRecorderButton: NSButton {
    var hotkey = Hotkey.default { didSet { showTitle() } }
    var onRecord: (Hotkey) -> Void = { _ in }
    var onRecording: (Bool) -> Void = { _ in }

    private(set) var isRecording = false {
        didSet {
            guard isRecording != oldValue else { return }
            showTitle()
            onRecording(isRecording)
        }
    }

    init() {
        super.init(frame: .zero)
        bezelStyle = .glass
        let body = NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        font = body.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: body.pointSize) } ?? body
        target = self
        action = #selector(toggleRecording)
        showTitle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("HotkeyRecorderButton is made in code") }

    private func showTitle() {
        title = isRecording ? "Type a shortcut…" : hotkey.display
    }

    override var acceptsFirstResponder: Bool { isEnabled }

    @objc private func toggleRecording() {
        if isRecording {
            isRecording = false
        } else if window?.makeFirstResponder(self) == true {
            isRecording = true
        }
    }

    override func resignFirstResponder() -> Bool {
        isRecording = false
        return super.resignFirstResponder()
    }

    /// Taken out of its window, or the window loses the keyboard (it was closed, or another
    /// one was clicked): the recording is over.
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        endRecording()
        if let window {
            NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: window)
        }
        if let newWindow {
            NotificationCenter.default.addObserver(self, selector: #selector(endRecording),
                                                   name: NSWindow.didResignKeyNotification, object: newWindow)
        }
    }

    @objc func endRecording() {
        isRecording = false
    }

    override func keyDown(with event: NSEvent) {
        if isRecording, !Self.isLeftToTheApp(event) { record(event) } else { super.keyDown(with: event) }
    }

    /// ⌘-combinations come this way first, before the menu bar looks at them.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard isRecording, event.type == .keyDown, window?.firstResponder === self, !Self.isLeftToTheApp(event) else {
            return super.performKeyEquivalent(with: event)
        }
        record(event)
        return true
    }

    /// ⌘W and ⌘Q are never taken as the hotkey: they go on to the menu bar, and close the
    /// window or quit as always. (A hotkey works in every app; these two are needed in all of them.)
    static func isLeftToTheApp(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        return modifiers == .command && ["w", "q"].contains(event.charactersIgnoringModifiers?.lowercased())
    }

    private func record(_ event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if event.keyCode == UInt16(kVK_Escape), modifiers.isEmpty {
            isRecording = false
        } else if modifiers.isEmpty {
            NSSound.beep()
        } else {
            onRecord(Hotkey(keyCode: UInt32(event.keyCode), modifiers: modifiers.rawValue))
            isRecording = false
        }
    }
}

/// The plugins: the installed ones (switch, update, remove) and the ones the repository
/// has besides (install), in one list.
struct PluginsSettings: View {
    @State private var registry = PluginRegistry.shared
    @State private var catalog = PluginCatalog.shared
    /// Why the Plugins folder or the example couldn't be made, when that went wrong.
    @State private var folderProblem: String?

    /// What the repository has that isn't installed.
    private var available: [PluginCatalog.Entry] {
        catalog.entries.filter { entry in !registry.plugins.contains { $0.id == entry.id } }
    }

    var body: some View {
        Form {
            Section {
                ForEach(registry.plugins) { installedRow($0) }
                ForEach(registry.problems.sorted(by: { $0.key < $1.key }), id: \.key) { file, problem in
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(file)
                            Text(problem).font(.caption).foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                }
                ForEach(available) { availableRow($0) }
                switch catalog.state {
                case .idle, .loading:
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Reading the plugin repository…").foregroundStyle(.secondary)
                    }
                case .failed(let why):
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("The plugin repository can't be reached")
                            Text(why).font(.caption).foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: "wifi.exclamationmark").foregroundStyle(.orange)
                    }
                case .loaded:
                    EmptyView()
                }
            } footer: {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Plugins come from Swiftty's plugin repository, where each one is reviewed, or from a .js file of your own in the Plugins folder. A plugin is a small program: it can run commands, read and write files on the machines your tabs are on, and use the network.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button("Open Plugins Folder") { openFolder() }
                        Button("Reload") { registry.reload(); catalog.refresh() }
                        Button("Add Example") { addExample() }
                            .help("Writes example.js, a small working plugin to start from")
                        Spacer()
                        Button("Open Repository") { NSWorkspace.shared.open(PluginCatalog.repository) }
                    }
                    if let folderProblem {
                        Label(folderProblem, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption).foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(height: 560)
        .onAppear {
            registry.reload()
            catalog.refresh()
        }
    }

    /// An installed plugin: switch it on and off; update or remove it.
    private func installedRow(_ plugin: PluginScript) -> some View {
        let entry = catalog.entry(for: plugin)
        return HStack {
            Toggle(isOn: Binding(get: { registry.isEnabled(plugin) }, set: { registry.setEnabled(plugin, $0) })) {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(plugin.name)
                        Text(plugin.summary).font(.caption).foregroundStyle(.secondary)
                        if let problem = plugin.problem ?? catalog.problems[plugin.id] {
                            Text(problem).font(.caption).foregroundStyle(.red)
                        }
                    }
                } icon: {
                    Image(systemName: plugin.symbol)
                }
            }
            if catalog.installing.contains(plugin.id) {
                ProgressView().controlSize(.small)
            } else if let entry, catalog.hasUpdate(for: plugin) {
                Button("Update") { catalog.install(entry) }
                    .help("The repository has a newer \(plugin.name)")
            }
        }
        .contextMenu {
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([plugin.file]) }
            Button("Remove", role: .destructive) { registry.remove(plugin) }
        }
    }

    /// A plugin the repository has: install it with a click.
    private func availableRow(_ entry: PluginCatalog.Entry) -> some View {
        HStack {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.name)
                    Text(catalog.problems[entry.id] ?? entry.summary)
                        .font(.caption)
                        .foregroundStyle(catalog.problems[entry.id] == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
                }
            } icon: {
                Image(systemName: entry.symbol ?? "puzzlepiece.extension")
            }
            .foregroundStyle(.secondary)
            Spacer()
            if catalog.installing.contains(entry.id) {
                ProgressView().controlSize(.small)
            } else {
                Button("Install") { catalog.install(entry) }
            }
        }
    }

    private func openFolder() {
        do {
            try FileManager.default.createDirectory(at: PluginRegistry.folder, withIntermediateDirectories: true)
            folderProblem = nil
            NSWorkspace.shared.open(PluginRegistry.folder)
        } catch {
            folderProblem = "The Plugins folder couldn't be made: \(error.localizedDescription)"
        }
    }

    private func addExample() {
        let file = PluginRegistry.folder.appendingPathComponent("example.js")
        do {
            try FileManager.default.createDirectory(at: PluginRegistry.folder, withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: file.path) {
                try Data(PluginRegistry.example.utf8).write(to: file)
            }
            folderProblem = nil
            registry.reload()
            NSWorkspace.shared.activateFileViewerSelecting([file])
        } catch {
            folderProblem = "The example couldn't be written: \(error.localizedDescription)"
        }
    }
}

struct HostsSettings: View {
    @Environment(AppModel.self) private var app
    @State private var adding = false
    @State private var removing: HostModel?
    @State private var problem: String?

    var body: some View {
        Form {
            Section {
                ForEach(app.hosts) { host in
                    HStack {
                        Image(systemName: host.symbol).frame(width: 20)
                        VStack(alignment: .leading) {
                            Text(host.title)
                            Text(host.subtitle).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if !host.isLocal {
                            Button("Remove", role: .destructive) {
                                if host.entryIsSwifttys { removing = host } else { app.removeHost(host.name) }
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
                // On the list, but the ssh config doesn't name them any more: they are
                // offered nowhere else until it does.
                ForEach(app.missingHosts) { host in
                    HStack {
                        Image(systemName: "exclamationmark.triangle").frame(width: 20).foregroundStyle(.orange)
                        VStack(alignment: .leading) {
                            Text(host.name)
                            Text(host.canBeIncludedAgain
                                 ? "Your ssh config no longer includes ~/.ssh/\(SSHConfig.ownFileName), where this host is"
                                 : "Not in your ssh config any more")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if host.canBeIncludedAgain {
                            Button("Include Again") { includeAgain() }.buttonStyle(.borderless)
                        }
                        Button("Remove", role: .destructive) { app.removeHost(host.name) }.buttonStyle(.borderless)
                    }
                }
            } header: {
                HStack {
                    Text("Hosts")
                    Spacer()
                    Button("Add Host…") { adding = true }
                }
            } footer: {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Tabs on other machines connect over ssh; the first time, Swiftty asks whether to install its backend there. Add Host… offers the hosts in your ssh config, and writes a new one into it.")
                        .font(.caption).foregroundStyle(.secondary)
                    if let problem = problem ?? app.settings.hostListProblem {
                        Label(problem, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption).foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(height: 320)
        .onAppear { app.refreshHosts() }
        .sheet(isPresented: $adding) { AddHostSheet() }
        .hostRemoval($removing)
    }

    private func includeAgain() {
        do {
            try app.includeOwnHostsAgain()
            problem = nil
        } catch {
            problem = error.message
        }
    }
}

/// Swiftty → About Swiftty.
struct AboutView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        VStack(spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 128, height: 128)
                .shadow(color: .black.opacity(0.2), radius: 12, y: 6)
            Text("Swiftty").font(.system(size: 28, weight: .bold, design: .rounded))
            Text(ReleaseNotes.current.isEmpty ? "Development build" : "Version \(ReleaseNotes.current)")
                .foregroundStyle(.secondary)
            Text("A native macOS terminal that is its own shell: a real prompt and command blocks, instead of a text UI.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 300)
            Divider().frame(width: 220)
            VStack(spacing: 4) {
                Link("Terminal engine: libghostty-vt", destination: URL(string: "https://ghostty.org")!)
            }
            .font(.caption)
        }
        .padding(32)
        .frame(width: 380)
        .glassEffect(.regular, in: .rect(cornerRadius: 28))
        .padding(12)
    }
}

struct UpdateSettings: View {
    @Bindable private var updater = Updater.shared

    var body: some View {
        Toggle("Check for updates automatically", isOn: $updater.automaticallyChecks)
        Toggle("Download and install updates automatically", isOn: $updater.automaticallyDownloads)
            .disabled(!updater.automaticallyChecks)
        HStack {
            Text("Version \(ReleaseNotes.current)")
                .foregroundStyle(.secondary)
            Spacer()
            Button("Check Now") { updater.checkForUpdates() }
                .disabled(!updater.canCheckForUpdates)
        }
    }
}
