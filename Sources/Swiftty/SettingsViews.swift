import AppKit
import SwiftUI

/// Swiftty → Settings… (⌘,).
struct SettingsView: View {
    @State private var tab = ProcessInfo.processInfo.environment["SWIFTTY_DEBUG_SETTINGS"] ?? "general"

    var body: some View {
        TabView(selection: $tab) {
            Tab("General", systemImage: "gearshape", value: "general") { GeneralSettings() }
            Tab("Quick Terminal", systemImage: "rectangle.inset.filled.on.rectangle", value: "quick") { QuickTerminalSettings() }
            Tab("Plugins", systemImage: "puzzlepiece.extension", value: "plugins") { PluginsSettings() }
            Tab("Hosts", systemImage: "server.rack", value: "hosts") { HostsSettings() }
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
                    HotkeyRecorder(hotkey: $settings.hotkey)
                }
                .disabled(!settings.quickTerminalEnabled)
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
struct HotkeyRecorder: View {
    @Binding var hotkey: Hotkey
    @State private var recording = false
    @State private var monitor: Any?

    var body: some View {
        Button {
            recording ? stop() : start()
        } label: {
            Text(recording ? "Type a shortcut…" : hotkey.display)
                .font(.system(.body, design: .rounded).weight(.medium))
                .frame(minWidth: 120)
        }
        .buttonStyle(.glass)
        .onDisappear { stop() }
    }

    private func start() {
        recording = true
        (NSApp.delegate as? AppDelegate)?.quick?.suspendHotkey(true)
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if event.keyCode == 0x35, mods.isEmpty { stop(); return nil } // Escape cancels
            guard !mods.isEmpty else { NSSound.beep(); return nil }
            hotkey = Hotkey(keyCode: UInt32(event.keyCode), modifiers: mods.rawValue)
            stop()
            return nil
        }
    }

    private func stop() {
        recording = false
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        (NSApp.delegate as? AppDelegate)?.quick?.suspendHotkey(false)
    }
}

/// The plugins: the installed ones (switch, update, remove) and the ones the repository
/// has besides (install), in one list.
struct PluginsSettings: View {
    @State private var registry = PluginRegistry.shared
    @State private var catalog = PluginCatalog.shared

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
                }
            }
        }
        .formStyle(.grouped)
        .frame(height: 560)
        .onAppear {
            registry.reload()
            catalog.refresh()
        }
        #if DEBUG
        // SWIFTTY_DEBUG_INSTALL=<id>: click Install for that plugin once the list is there.
        .onChange(of: catalog.state) {
            if let id = ProcessInfo.processInfo.environment["SWIFTTY_DEBUG_INSTALL"],
               let entry = catalog.entries.first(where: { $0.id == id }), !catalog.isInstalled(entry) {
                catalog.install(entry)
            }
        }
        #endif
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
        try? FileManager.default.createDirectory(at: PluginRegistry.folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(PluginRegistry.folder)
    }

    private func addExample() {
        try? FileManager.default.createDirectory(at: PluginRegistry.folder, withIntermediateDirectories: true)
        let file = PluginRegistry.folder.appendingPathComponent("example.js")
        if !FileManager.default.fileExists(atPath: file.path) {
            try? Data(PluginRegistry.example.utf8).write(to: file)
        }
        registry.reload()
        NSWorkspace.shared.activateFileViewerSelecting([file])
    }
}

struct HostsSettings: View {
    @Environment(AppModel.self) private var app
    @State private var adding = false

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
                        switch host.source {
                        case .local: EmptyView()
                        case .sshConfig: Text("ssh config").font(.caption).foregroundStyle(.secondary)
                        case .added: Button("Remove", role: .destructive) { app.removeHost(host) }.buttonStyle(.borderless)
                        }
                    }
                }
            } footer: {
                HStack(alignment: .top) {
                    Text("Tabs on other machines connect over ssh; the first time, Swiftty asks whether to install its backend there. Hosts in ~/.ssh/config are listed automatically.")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Add Host…") { adding = true }
                }
            }
        }
        .formStyle(.grouped)
        .frame(height: 320)
        .onAppear { app.refreshHosts() }
        .sheet(isPresented: $adding) { AddHostSheet() }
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
            Text("Version \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1")")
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
    @State private var updater = Updater.shared
    @State private var checks = Updater.shared.automaticallyChecks
    @State private var downloads = Updater.shared.automaticallyDownloads

    var body: some View {
        Toggle("Check for updates automatically", isOn: $checks)
            .onChange(of: checks) { updater.automaticallyChecks = checks }
        Toggle("Download and install updates automatically", isOn: $downloads)
            .onChange(of: downloads) { updater.automaticallyDownloads = downloads }
            .disabled(!checks)
        HStack {
            Text("Version \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")")
                .foregroundStyle(.secondary)
            Spacer()
            Button("Check Now") { updater.checkForUpdates() }
                .disabled(!updater.canCheckForUpdates)
        }
    }
}
