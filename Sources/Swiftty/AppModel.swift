import AppKit
import Observation
import SwiftUI

/// One tab: a shell on a host.
@MainActor
@Observable
final class TabModel: Identifiable, Hashable {
    nonisolated let id = UUID()
    let pane: PaneModel
    /// A name the person gave the tab, if any.
    var customName: String?

    var host: HostModel { pane.host }

    init(host: HostModel, cwd: String?) {
        pane = PaneModel(host: host, cwd: cwd)
    }

    /// What the tab is called: its custom name, else the running command, the folder, or the title.
    var title: String {
        if let customName, !customName.isEmpty { return customName }
        if let command = pane.runningCommand?.command, !command.isEmpty { return command }
        if !pane.cwd.isEmpty {
            if pane.cwd == pane.shell.home { return "~" }
            return (pane.cwd as NSString).lastPathComponent
        }
        if !pane.title.isEmpty { return pane.title }
        return host.isLocal ? "Shell" : host.name
    }

    /// The shell's folder, with the home directory shortened to "~".
    var path: String { pane.cwd.isEmpty ? "" : pane.shell.abbreviated(pane.cwd) }

    /// True while a command runs in it (closing the tab would end that command).
    var isBusy: Bool { pane.runningCommand != nil && pane.status == .live }

    nonisolated static func == (a: TabModel, b: TabModel) -> Bool { a.id == b.id }
    nonisolated func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// One Swiftty window (or the Quick Terminal): its tabs and which one is selected.
@MainActor
@Observable
final class WindowState {
    /// Tabs on the same host sit together, in the order the hosts first appeared.
    private(set) var tabs: [TabModel] = []
    var selectedTab: TabModel?
    /// Set when the last tab closed: the window should close too.
    private(set) var isEmpty = false
    /// ⌘⇧T: the "new tab on which host?" picker is showing.
    var pickingHost = false
    /// A busy tab the person asked to close, waiting for their answer.
    var closing: TabModel?

    @ObservationIgnored private let app: AppModel

    init(app: AppModel) { self.app = app }

    /// The sidebar's sections: each host with its tabs.
    var sections: [(host: HostModel, tabs: [TabModel])] {
        var order: [HostModel] = []
        var byHost: [String: [TabModel]] = [:]
        for tab in tabs {
            if byHost[tab.host.id] == nil { order.append(tab.host) }
            byHost[tab.host.id, default: []].append(tab)
        }
        return order.map { ($0, byHost[$0.id] ?? []) }
    }

    func select(_ tab: TabModel) { selectedTab = tab }

    func selectTab(offset: Int) {
        guard let selectedTab, let i = tabs.firstIndex(of: selectedTab) else { return }
        self.selectedTab = tabs[(i + offset + tabs.count) % tabs.count]
    }

    func selectTab(index: Int) {
        if tabs.indices.contains(index) { selectedTab = tabs[index] }
    }

    /// New tab on the selected tab's host (or this Mac), starting in the same folder.
    func newTab() {
        newTab(on: selectedTab?.host ?? app.local)
    }

    @discardableResult
    func newTab(on host: HostModel) -> TabModel {
        let cwd = selectedTab.flatMap { $0.host.id == host.id && !$0.pane.cwd.isEmpty ? $0.pane.cwd : nil }
        let tab = TabModel(host: host, cwd: cwd)
        tab.pane.onExit = { [weak self, weak tab] in
            if let self, let tab { self.shellEnded(tab) }
        }
        // Next to the host's other tabs.
        if let last = tabs.lastIndex(where: { $0.host.id == host.id }) {
            tabs.insert(tab, at: last + 1)
        } else {
            tabs.append(tab)
        }
        isEmpty = false
        selectedTab = tab
        return tab
    }

    /// The shell ended by itself. A shell that never got to a prompt and failed (ssh that
    /// couldn't connect, say) stays up, so what it printed can be read.
    private func shellEnded(_ tab: TabModel) {
        if case .exited(let code) = tab.pane.status, code != 0, !tab.pane.reachedPrompt { return }
        remove(tab)
    }

    /// Close a tab, asking first when a command is still running in it.
    func requestClose(_ tab: TabModel) {
        if tab.isBusy && app.settings.confirmCloseBusy {
            closing = tab
        } else {
            close(tab)
        }
    }

    /// Close a tab: its shell ends.
    func close(_ tab: TabModel) {
        if closing == tab { closing = nil }
        tab.pane.stop()
        remove(tab)
    }

    /// The window is going away: every shell in it ends.
    func closeAll() {
        for tab in tabs { tab.pane.stop() }
        tabs = []
        selectedTab = nil
    }

    private func remove(_ tab: TabModel) {
        guard let i = tabs.firstIndex(of: tab) else { return }
        tabs.remove(at: i)
        if selectedTab == tab { selectedTab = tabs.isEmpty ? nil : tabs[min(i, tabs.count - 1)] }
        if tabs.isEmpty { isEmpty = true }
    }
}

/// Everything the app shares between windows: the hosts, history, settings, and which
/// window is which.
@MainActor
@Observable
final class AppModel {
    /// This Mac first, then ssh hosts.
    private(set) var hosts: [HostModel]
    let local: HostModel
    let history = CommandHistory.shared
    let settings = AppSettings.shared

    /// The host the next new window opens its first tab on (this Mac when nil).
    @ObservationIgnored var hostForNextWindow: HostModel?
    @ObservationIgnored private var windowStates: [ObjectIdentifier: WindowState] = [:]
    /// Fires when the number of normal windows changes (for hiding the Dock icon).
    @ObservationIgnored var onWindowCountChange: ((Int) -> Void)?
    /// The Quick Terminal's tabs (it isn't one of the normal windows).
    @ObservationIgnored weak var quickState: WindowState?

    init() {
        let local = HostModel()
        self.local = local
        hosts = [local]
        refreshHosts()
    }

    // MARK: Hosts

    /// A host the person added by hand (the rest come from ~/.ssh/config).
    struct SavedHost: Codable, Hashable {
        var name: String
        var destination: String
    }

    private(set) var savedHosts: [SavedHost] = {
        guard let data = UserDefaults.standard.data(forKey: "hosts"),
              let list = try? JSONDecoder().decode([SavedHost].self, from: data) else { return [] }
        return list
    }() {
        didSet { if let data = try? JSONEncoder().encode(savedHosts) { UserDefaults.standard.set(data, forKey: "hosts") } }
    }

    func host(_ id: String) -> HostModel? { hosts.first { $0.id == id } }

    /// Read the host list again: the ones added in Swiftty, then ~/.ssh/config's.
    /// Hosts already known keep their model, so open tabs and what's known about them stay.
    func refreshHosts() {
        var list = [local]
        var seen: Set<String> = [local.id]
        func add(_ name: String, _ destination: String, _ source: HostModel.Source, _ address: String?) {
            let id = "ssh:" + destination
            guard seen.insert(id).inserted else { return }
            if let known = host(id), known.source == source, known.name == name, known.address == address {
                list.append(known)
            } else {
                list.append(HostModel(name: name, destination: destination, source: source, address: address))
            }
        }
        for saved in savedHosts { add(saved.name, saved.destination, .added, nil) }
        for entry in SSH.configuredHosts() { add(entry.alias, entry.alias, .sshConfig, entry.address) }
        if list.map(\.id) != hosts.map(\.id) || !zip(list, hosts).allSatisfy({ $0 === $1 }) { hosts = list }
    }

    struct HostError: Error { var message: String }

    func addHost(name: String, destination: String) throws {
        let destination = destination.hasPrefix("ssh://") ? String(destination.dropFirst(6)) : destination
        guard SSH.isValidDestination(destination) else {
            throw HostError(message: "That doesn't look like something ssh can connect to. Use user@host or a name from your ssh config.")
        }
        guard host("ssh:" + destination) == nil else { throw HostError(message: "That host is already in the list.") }
        savedHosts.append(SavedHost(name: name.isEmpty ? destination : name, destination: destination))
        refreshHosts()
    }

    /// Forget a host added in Swiftty. Its open tabs keep running.
    func removeHost(_ host: HostModel) {
        guard host.source == .added, let destination = host.destination else { return }
        savedHosts.removeAll { $0.destination == destination }
        refreshHosts()
    }

    // MARK: Windows

    func register(_ window: NSWindow, state: WindowState) {
        windowStates[ObjectIdentifier(window)] = state
        onWindowCountChange?(normalWindowCount)
    }

    /// A normal window closed: its shells end with it.
    func windowClosed(_ window: NSWindow) {
        windowStates.removeValue(forKey: ObjectIdentifier(window))?.closeAll()
        onWindowCountChange?(normalWindowCount)
    }

    var normalWindowCount: Int { windowStates.count }

    func state(for window: NSWindow?) -> WindowState? {
        window.flatMap { windowStates[ObjectIdentifier($0)] }
    }

    /// Tabs with a command still running, in every window and the Quick Terminal.
    var busyTabCount: Int {
        (Array(windowStates.values) + [quickState].compactMap { $0 }).flatMap(\.tabs).filter(\.isBusy).count
    }
}
