import AppKit
import Observation
import SwiftUI

/// One tab: a shell kept by Swiftty's backend, on this Mac or on another machine.
@MainActor
@Observable
final class TabModel: Identifiable, Hashable {
    nonisolated let id = UUID()
    let pane: PaneModel
    /// A name the person gave the tab, if any.
    var customName: String?

    let host: HostModel

    init(host: HostModel, cwd: String?) {
        self.host = host
        pane = PaneModel(cwd: host.isLocal ? cwd : nil, ssh: host.destination, hostName: host.name)
    }

    /// What the tab is called: its custom name, else the running command, the folder, or the title.
    var title: String {
        if let customName, !customName.isEmpty { return customName }
        if let command = pane.running?.command, !command.isEmpty { return command }
        if pane.cwd == pane.context.home { return "~" }
        return (pane.cwd as NSString).lastPathComponent
    }

    /// The shell's folder, with the home directory shortened to "~".
    var path: String { pane.shell.abbreviated(pane.cwd) }

    /// True while a command runs in it (closing the tab would end that command).
    var isBusy: Bool { pane.running != nil }

    /// True while a file is open in it with changes that aren't saved (closing the tab would lose them).
    var hasUnsavedFile: Bool { pane.session?.isEdited == true }

    nonisolated static func == (a: TabModel, b: TabModel) -> Bool { a.id == b.id }
    nonisolated func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// What a new window is asked to open with. Every request is its own (the token): for a
/// value it already presents, SwiftUI brings that window forward instead of opening one.
struct WindowRequest: Codable, Hashable {
    /// The id of the host the first tab opens on; this Mac when nil.
    var host: String?
    var token = UUID()
}

/// What a window shows over itself: one sheet at a time.
enum WindowSheet: Identifiable {
    case welcome
    case whatsNew(version: String)
    /// `offered`: Swiftty brought it up itself (the one-time offer); the person didn't ask.
    case startupFile(StartupFile, offered: Bool)
    case addHost

    var id: String {
        switch self {
        case .welcome: "welcome"
        case .whatsNew(let version): "whatsNew:" + version
        case .startupFile(let file, _): "startupFile:" + file.id.uuidString
        case .addHost: "addHost"
        }
    }
}

/// What a window that just opened has to say first, going by what the person has seen so far.
struct WindowGreeting: Equatable {
    enum Sheet: Equatable {
        case welcome
        case whatsNew(version: String)
        case startupFile
    }

    var sheet: Sheet?
    /// The running version's release notes count as seen from now on.
    var marksNotesSeen = false
    /// The startup file counts as offered from now on (also when this Mac has one and there was nothing to offer).
    var marksStartupFileOffered = false

    /// - Parameters:
    ///   - isFirstWindow: no other window is open.
    ///   - unseenNotes: the version whose notes are due (the app was updated), if any.
    ///   - startupFileMissing: this Mac has no ~/.swifttyrc yet.
    static func decide(onboardingDone: Bool, isFirstWindow: Bool, unseenNotes: String?,
                       startupFileOffered: Bool, startupFileMissing: Bool) -> WindowGreeting {
        // Someone new: the welcome, once, in the first window. It settles the rest when it is finished.
        guard onboardingDone else { return WindowGreeting(sheet: isFirstWindow ? .welcome : nil) }
        // The app was updated: what changed, once. The startup file's turn comes after that sheet.
        if let unseenNotes { return WindowGreeting(sheet: .whatsNew(version: unseenNotes), marksNotesSeen: true) }
        var greeting = afterWhatsNew(startupFileOffered: startupFileOffered, startupFileMissing: startupFileMissing)
        greeting.marksNotesSeen = true
        return greeting
    }

    /// Someone who used Swiftty while it still read zsh's startup files is offered, once, to
    /// bring that setup over.
    static func afterWhatsNew(startupFileOffered: Bool, startupFileMissing: Bool) -> WindowGreeting {
        guard !startupFileOffered else { return WindowGreeting() }
        return WindowGreeting(sheet: startupFileMissing ? .startupFile : nil, marksStartupFileOffered: true)
    }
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
    /// A tab's name is being edited: the keyboard is that field's until it is done.
    var editingTabName = false
    /// A busy tab the person asked to close, waiting for their answer.
    var closing: TabModel?
    /// The sheet over the window, if any. It is put up with `present(_:)`; the sheet's own
    /// dismissal sets this back to nil.
    var sheet: WindowSheet?
    /// The Quick Terminal's state: a panel, with no sidebar, no sheets, and nothing to close but its tabs.
    let isQuickTerminal: Bool

    @ObservationIgnored private let app: AppModel
    /// What comes up when the sheet that is showing has been dismissed, if anything.
    @ObservationIgnored private var sheetAfterThis: (() -> WindowSheet?)?

    init(app: AppModel, isQuickTerminal: Bool = false) {
        self.app = app
        self.isQuickTerminal = isQuickTerminal
    }

    /// A sheet or a question is up over the window: the menu's commands wait until it is answered.
    var isPresenting: Bool { sheet != nil || closing != nil }

    /// The sidebar's selection. A click on the list's empty space selects nothing there, and
    /// a window always shows one of its tabs: that leaves the selection as it is.
    var sidebarSelection: TabModel? {
        get { selectedTab }
        set { if let newValue { selectedTab = newValue } }
    }

    /// Whether the "close this busy tab?" question is up.
    var isAskingToClose: Bool {
        get { closing != nil }
        set { if !newValue { closing = nil } }
    }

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
        // Next to a tab on this Mac, start in its folder. (Another machine's folder is only
        // known once the backend runs there.)
        let cwd = selectedTab.flatMap { $0.host.id == host.id && host.isLocal ? $0.pane.cwd : nil }
        let tab = TabModel(host: host, cwd: cwd)
        tab.pane.onExit = { [weak self, weak tab] in
            if let self, let tab { self.remove(tab) }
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

    /// What stands between asking for a tab to close and closing it.
    enum CloseStep: Equatable {
        case askAboutFile, askAboutProgram, close
    }

    /// A file with changes that aren't saved asks first; then a running program, if the
    /// person wants to be asked about those.
    nonisolated static func closeStep(unsavedFile: Bool, busy: Bool, confirmsBusy: Bool) -> CloseStep {
        if unsavedFile { return .askAboutFile }
        return busy && confirmsBusy ? .askAboutProgram : .close
    }

    /// Close a tab, asking first when that would lose something: a file's unsaved changes
    /// (the editor asks, and the tab stays), or a command that is still running.
    func requestClose(_ tab: TabModel) {
        switch Self.closeStep(unsavedFile: tab.hasUnsavedFile, busy: tab.isBusy, confirmsBusy: app.settings.confirmCloseBusy) {
        case .askAboutFile:
            selectedTab = tab
            tab.pane.session?.requestClose()
        case .askAboutProgram:
            closing = tab
        case .close:
            close(tab)
        }
    }

    /// What ⌘W closes: whatever is over the selected tab, topmost first, then the tab.
    enum Front: Equatable {
        case hostPicker, file, fileBrowser, output, variables, tab
    }

    /// The order things are stacked in: the host picker is over the whole window; over a
    /// tab are the open file, the file browser, a block's whole output and the variables list.
    nonisolated static func front(pickingHost: Bool, fileOpen: Bool, browsingFiles: Bool,
                                  viewingOutput: Bool, showingVariables: Bool) -> Front {
        if pickingHost { return .hostPicker }
        if fileOpen { return .file }
        if browsingFiles { return .fileBrowser }
        if viewingOutput { return .output }
        return showingVariables ? .variables : .tab
    }

    /// ⌘W: what is in front goes first (an open file asks about changes that aren't saved).
    func closeFront() {
        guard let tab = selectedTab else { return }
        let pane = tab.pane
        switch Self.front(pickingHost: pickingHost, fileOpen: pane.session != nil, browsingFiles: pane.browser != nil,
                          viewingOutput: pane.viewing != nil, showingVariables: pane.showingEnvironment) {
        case .hostPicker:
            pickingHost = false
        case .file:
            pane.session?.requestClose()
        case .fileBrowser:
            pane.browser?.close()
        case .output:
            pane.viewing = nil
        case .variables:
            pane.showingEnvironment = false
        case .tab:
            requestClose(tab)
        }
    }

    /// Close Window: a file with changes that aren't saved asks first, and the window stays.
    /// False when no tab has one, and the window can go.
    func askAboutUnsavedFile() -> Bool {
        guard let tab = tabs.first(where: \.hasUnsavedFile) else { return false }
        selectedTab = tab
        tab.pane.session?.requestClose()
        return true
    }

    /// Put a sheet up over the window. (The Quick Terminal's panel shows none.)
    func present(_ sheet: WindowSheet) {
        guard !isQuickTerminal else { return }
        self.sheet = sheet
    }

    /// Shell › Startup File…: the startup file of the selected tab's machine.
    func showStartupFile() {
        guard !isQuickTerminal, let pane = selectedTab?.pane else { return }
        present(.startupFile(StartupFile(pane: pane), offered: false))
    }

    /// What the window opens with (the welcome, what's new, the startup file's offer).
    /// - Parameter next: asked once that sheet has been dismissed, for the one that follows it.
    func greet(with greeting: WindowSheet?, then next: (() -> WindowSheet?)? = nil) {
        guard let greeting else { return }
        present(greeting)
        sheetAfterThis = next
    }

    /// The sheet was dismissed: the one that was waiting behind it takes its place. (If
    /// another sheet is up by now, the one waiting keeps waiting.)
    func sheetDismissed() {
        guard sheet == nil, let next = sheetAfterThis else { return }
        sheetAfterThis = nil
        if let sheet = next() { present(sheet) }
    }

    /// Close a tab: what runs in it ends.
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

/// Everything the app shares between windows: the hosts, history, settings, the open
/// windows and which of them the menu's commands act on.
@MainActor
@Observable
final class AppModel {
    /// This Mac first, then ssh hosts.
    private(set) var hosts: [HostModel]
    let local: HostModel
    let history = CommandHistory.shared
    let settings: AppSettings

    /// The normal windows that are open, in the order they opened.
    private(set) var windows: [WindowState] = []
    /// The window (or the Quick Terminal) that last said it has the keyboard. Nil while
    /// none does (Settings is in front, another app is active). The menu's commands don't
    /// act on this directly: see `commandTarget`.
    private(set) var activeWindowState: WindowState?
    /// The Quick Terminal, from the moment the app has launched.
    var quick: QuickTerminalController?

    /// - Parameter settings: the app's preferences (ones of their own in tests).
    init(settings: AppSettings = .shared) {
        self.settings = settings
        let local = HostModel()
        self.local = local
        hosts = [local]
        refreshHosts()
    }

    // MARK: Hosts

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
        for saved in settings.savedHosts { add(saved.name, saved.destination, .added, nil) }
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
        settings.savedHosts.append(SavedHost(name: name.isEmpty ? destination : name, destination: destination))
        refreshHosts()
    }

    /// Forget a host added in Swiftty. Its open tabs keep running.
    func removeHost(_ host: HostModel) {
        guard host.source == .added, let destination = host.destination else { return }
        settings.savedHosts.removeAll { $0.destination == destination }
        refreshHosts()
    }

    // MARK: Windows

    /// A window opened: its state, with a first tab on the host that was asked for, and with
    /// what Swiftty has to say first (the welcome, what's new, the startup file's offer).
    func windowOpened(_ request: WindowRequest) -> WindowState {
        let state = WindowState(app: self)
        state.newTab(on: request.host.flatMap(host) ?? local)
        // After the What's New sheet, the startup file has its turn.
        state.greet(with: settle(.decide(
            onboardingDone: settings.onboardingDone, isFirstWindow: windows.isEmpty,
            unseenNotes: ReleaseNotes.carried.unseen(current: ReleaseNotes.current, seen: settings.notesSeenFor)?.number,
            startupFileOffered: settings.startupFileOffered, startupFileMissing: StartupFile.missingHere))
        ) { [unowned self] in
            settle(.afterWhatsNew(startupFileOffered: settings.startupFileOffered, startupFileMissing: StartupFile.missingHere))
        }
        add(state)
        return state
    }

    /// Count a window as open.
    func add(_ state: WindowState) {
        windows.append(state)
    }

    /// A window closed: its shells end with it.
    func windowClosed(_ state: WindowState) {
        state.closeAll()
        windows.removeAll { $0 === state }
        setActive(state, false)
    }

    /// A window got or lost the keyboard. Which of two windows reports first isn't known:
    /// only the one that was active steps down.
    func setActive(_ state: WindowState, _ active: Bool) {
        if active {
            activeWindowState = state
        } else if activeWindowState === state {
            activeWindowState = nil
        }
    }

    /// The window (or the Quick Terminal) the menu's commands act on: the one with the
    /// keyboard, unless a sheet or a question is up over it. A window keeps looking active
    /// while its own sheet has the keyboard, so that is checked here and not left to it.
    var commandTarget: WindowState? {
        guard let state = activeWindowState, !state.isPresenting else { return nil }
        return state
    }

    /// What ⌘W closes.
    enum CloseTarget {
        /// What is in front in this window: something open over its selected tab, or the tab.
        case front(WindowState)
        /// No window with tabs has the keyboard (Settings, About): the window that has it.
        case keyWindow
        /// A sheet or a question is up over the active window: nothing, until it is answered.
        case nothing
    }

    var closeTarget: CloseTarget {
        guard activeWindowState != nil else { return .keyWindow }
        return commandTarget.map(CloseTarget.front) ?? .nothing
    }

    /// Record what a greeting settles, and make the sheet it calls for.
    private func settle(_ greeting: WindowGreeting) -> WindowSheet? {
        if greeting.marksNotesSeen, settings.notesSeenFor != ReleaseNotes.current { settings.notesSeenFor = ReleaseNotes.current }
        if greeting.marksStartupFileOffered { settings.startupFileOffered = true }
        switch greeting.sheet {
        case .welcome: return .welcome
        case .whatsNew(let version): return .whatsNew(version: version)
        case .startupFile: return .startupFile(StartupFile(), offered: true)
        case nil: return nil
        }
    }

    /// Every tab there is: the windows' and the Quick Terminal's.
    private var allTabs: [TabModel] {
        (windows + [quick?.state].compactMap { $0 }).flatMap(\.tabs)
    }

    /// Tabs with a command still running.
    var busyTabCount: Int { allTabs.filter(\.isBusy).count }

    /// Tabs with a file open whose changes aren't saved.
    var unsavedFileCount: Int { allTabs.filter(\.hasUnsavedFile).count }

    /// What quitting would lose, as the question to ask first; nil when it loses nothing.
    nonisolated static func quitWarning(busyTabs: Int, unsavedFiles: Int) -> String? {
        var sentences: [String] = []
        if busyTabs == 1 {
            sentences.append("A command is still running in one tab. Quitting ends it.")
        } else if busyTabs > 1 {
            sentences.append("Commands are still running in \(busyTabs) tabs. Quitting ends them.")
        }
        if unsavedFiles == 1 {
            sentences.append("A file open in the editor has changes that aren't saved. Quitting loses them.")
        } else if unsavedFiles > 1 {
            sentences.append("\(unsavedFiles) files open in the editor have changes that aren't saved. Quitting loses them.")
        }
        return sentences.isEmpty ? nil : sentences.joined(separator: " ")
    }

    /// Running commands count only when the person wants to be asked about them; unsaved
    /// changes always do.
    var quitWarning: String? {
        Self.quitWarning(busyTabs: settings.confirmCloseBusy ? busyTabCount : 0, unsavedFiles: unsavedFileCount)
    }

    // MARK: The Dock

    /// With the Quick Terminal on, Swiftty can leave the Dock while no normal window is open:
    /// the hotkey keeps working, and the next window brings the icon back.
    nonisolated static func hidesDockIcon(windowCount: Int, quickTerminalEnabled: Bool, hideDockWithoutWindows: Bool) -> Bool {
        windowCount == 0 && quickTerminalEnabled && hideDockWithoutWindows
    }

    var hidesDockIcon: Bool {
        Self.hidesDockIcon(windowCount: windows.count, quickTerminalEnabled: settings.quickTerminalEnabled,
                           hideDockWithoutWindows: settings.hideDockWithoutWindows)
    }
}
