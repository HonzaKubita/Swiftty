import AppKit
import Observation
import SwiftUI

/// One tab: one pane, or several sharing its room. Each pane is a shell of its own, kept by
/// Swiftty's backend, on the tab's machine (this Mac or another).
@MainActor
@Observable
final class TabModel: Identifiable, Hashable {
    nonisolated let id = UUID()
    /// How the tab's room is shared between its panes.
    private(set) var layout: SplitTree<PaneModel>
    /// The pane that has the keyboard while the tab is the selected one, and that the
    /// menu's commands act on.
    private(set) var pane: PaneModel
    /// A name the person gave the tab, if any.
    var customName: String?
    /// An icon the person gave the tab (a system symbol's name), if any.
    var icon: String?
    /// The last pane is gone: the tab is to go too.
    @ObservationIgnored var onEmpty: (() -> Void)?
    /// A pane ran `ssh host` as Swiftty's own command: the window is to walk the person
    /// through connecting to that host.
    @ObservationIgnored var onConnect: ((ConnectRequest) -> Void)?

    let host: HostModel

    init(host: HostModel, cwd: String?) {
        self.host = host
        let first = PaneModel(cwd: host.isLocal ? cwd : nil, ssh: host.destination, hostName: host.name)
        pane = first
        layout = .leaf(first)
        adopt(first)
    }

    /// The tab's panes, in reading order.
    var panes: [PaneModel] { layout.leaves }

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
    var isBusy: Bool { panes.contains(where: \.isBusy) }

    /// A pane with a file open that has changes that aren't saved (closing the tab would lose them).
    var paneWithUnsavedFile: PaneModel? { panes.first { $0.session?.isEdited == true } }
    var hasUnsavedFile: Bool { paneWithUnsavedFile != nil }

    // MARK: Panes

    /// What a pane asks of its tab.
    private func adopt(_ new: PaneModel) {
        // `exit`, or what the pane was there for is done: the pane goes.
        new.onExit = { [weak self, weak new] in
            if let self, let new { self.close(new) }
        }
        new.onConnect = { [weak self, weak new] host in
            self?.onConnect?(ConnectRequest(connectTo: host, pane: new))
        }
        new.onOpenBeside = { [weak self, weak new] document in
            if let self, let new { self.open(document, beside: new) }
        }
    }

    /// A pane on the tab's machine, starting in the folder `other` is in (on this Mac;
    /// another machine's folder is only known to its backend).
    private func newPane(like other: PaneModel, in folder: String? = nil) -> PaneModel {
        let new = PaneModel(cwd: host.isLocal ? (folder ?? other.cwd) : nil, ssh: host.destination, hostName: host.name)
        adopt(new)
        return new
    }

    /// Give a pane the keyboard (a click into it).
    func focus(_ other: PaneModel) {
        if layout.contains(other) { pane = other }
    }

    /// ⌥⌘ with an arrow: the pane next to the one that has the keyboard.
    func focus(_ direction: SplitDirection) {
        if let next = layout.neighbor(of: pane, direction) { pane = next }
    }

    /// ⌘D, ⇧⌘D and their ⌥ twins: another shell on that side of the pane that has the
    /// keyboard, which gets the keyboard.
    @discardableResult
    func split(_ direction: SplitDirection) -> PaneModel {
        let new = newPane(like: pane)
        layout = layout.inserting(new, direction, of: pane)
        pane = new
        return new
    }

    /// Show a file in a pane of its own, to the right of `source` (the file browser's
    /// "open beside"). The pane is there for the file: it goes when the file is closed.
    private func open(_ document: OpenDocument, beside source: PaneModel) {
        let new = newPane(like: source, in: (document.path as NSString).deletingLastPathComponent)
        new.show(document)
        layout = layout.inserting(new, beside: source, axis: .sideBySide)
        pane = new
    }

    /// ⌃⌘ with an arrow: the divider beside the pane that has the keyboard goes that way.
    func moveDivider(_ direction: SplitDirection) {
        layout = layout.movingDivider(nearest: pane, direction)
    }

    /// A divider was dragged.
    func setShare(_ share: Double, ofSplit split: UUID) {
        layout = layout.settingShare(share, ofSplit: split)
    }

    /// Close a pane: what runs in it ends, and what shared a split with it gets its room.
    /// The last pane takes the tab with it.
    func close(_ closed: PaneModel) {
        guard layout.contains(closed) else { return }
        // The keyboard goes to the pane that was beside it.
        let leaves = layout.leaves
        let index = leaves.firstIndex(of: closed) ?? 0
        closed.stop()
        guard let rest = layout.removing(closed) else {
            onEmpty?()
            return
        }
        layout = rest
        if pane === closed {
            let left = rest.leaves
            pane = left[min(max(index - 1, 0), left.count - 1)]
        }
    }

    /// The tab is going: every shell in it ends.
    func stop() {
        for pane in panes { pane.stop() }
    }

    nonisolated static func == (a: TabModel, b: TabModel) -> Bool { a.id == b.id }
    nonisolated func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

extension PaneModel: Hashable {
    nonisolated static func == (a: PaneModel, b: PaneModel) -> Bool { a === b }
    nonisolated func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

/// What a new window is asked to open with. Every request is its own (the token): for a
/// value it already presents, SwiftUI brings that window forward instead of opening one.
struct WindowRequest: Codable, Hashable {
    /// The id of the host the first tab opens on; this Mac when nil.
    var host: String?
    var token = UUID()
}

/// A host to connect to, for the sheet that walks the person through it.
struct ConnectRequest {
    /// The host as far as it is known: `host`, `user@host`, `user@host:port`, or nothing yet.
    var connectTo = ""
    /// The pane `ssh host` was typed in, when that is where this comes from: the ssh
    /// program can be run there instead.
    weak var pane: PaneModel?
    let id = UUID()
}

/// What a window shows over itself: one sheet at a time.
enum WindowSheet: Identifiable {
    case welcome
    case whatsNew(version: String)
    /// `offered`: Swiftty brought it up itself (the one-time offer); the person didn't ask.
    case startupFile(StartupFile, offered: Bool)
    case addHost
    case connect(ConnectRequest)

    var id: String {
        switch self {
        case .welcome: "welcome"
        case .whatsNew(let version): "whatsNew:" + version
        case .startupFile(let file, _): "startupFile:" + file.id.uuidString
        case .addHost: "addHost"
        case .connect(let request): "connect:" + request.id.uuidString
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
    private(set) var tabs: [TabModel] {
        get { tabList }
        set { withAnimation(Self.tabMotion) { tabList = newValue } }
    }
    var selectedTab: TabModel? {
        get { shownTab }
        set { withAnimation(Self.tabMotion) { shownTab = newValue } }
    }
    /// How the window's views follow a change of its tabs or of the selected one: a tab
    /// makes room for a new one, the selection moves to the next. Every such change is
    /// made with it, wherever it comes from (a click, the menu, a tab that ended).
    static let tabMotion = Animation.spring(duration: 0.3, bounce: 0.15)
    private var tabList: [TabModel] = []
    private var shownTab: TabModel?
    /// Set when the last tab closed: the window should close too.
    private(set) var isEmpty = false
    /// The window is in full screen: its close, minimize and zoom buttons and the system's
    /// toolbar are away then, and come down with the menu bar.
    private(set) var isFullScreen = false
    /// ⌘⇧T: the "new tab on which host?" picker is showing.
    var pickingHost = false

    /// The window went into full screen, or came out of it.
    ///
    /// Not animated: the window is laying itself out for its way in or out just then, and
    /// an animated change of its bar on top of that is more layout passes than AppKit
    /// allows a window, which ends the app.
    func fullScreenChanged(to isFullScreen: Bool) {
        if self.isFullScreen != isFullScreen { self.isFullScreen = isFullScreen }
    }
    /// A tab's name is being edited: the keyboard is that field's until it is done.
    var editingTabName = false
    /// The tab whose name field is up, and where: the window shows a tab in its strip and in
    /// its sidebar, and the field is in the one that was asked.
    struct Renaming: Equatable {
        enum Place { case strip, sidebar }
        var tab: TabModel
        var place: Place
    }
    var renaming: Renaming?
    /// Where a tab that is being dragged over this window's tabs would go: just before or
    /// just after one of them, in the strip or in the sidebar. A line is drawn there.
    struct Insertion: Equatable {
        var tab: TabModel
        var after: Bool
        var place: Renaming.Place
    }
    var insertion: Insertion? {
        get { shownInsertion }
        set { withAnimation(.snappy(duration: 0.16)) { shownInsertion = newValue } }
    }
    private var shownInsertion: Insertion?

    /// The place beside a tab, said one way: the room between two tabs of a machine is
    /// "before the second" (never "after the first"), so the line drawn there has one place
    /// to be whichever of the two the pointer is over. Only after a machine's last tab is
    /// it "after".
    func insertion(beside tab: TabModel, after: Bool, place: Renaming.Place) -> Insertion {
        if after, let index = tabs.firstIndex(of: tab), tabs.indices.contains(index + 1), tabs[index + 1].host.id == tab.host.id {
            return Insertion(tab: tabs[index + 1], after: false, place: place)
        }
        return Insertion(tab: tab, after: after, place: place)
    }
    /// The tab whose icon picker is up, and where (as for the name field).
    var pickingIcon: Renaming?

    /// Where the menu's commands show something of the selected tab's: along the top where
    /// the tabs are shown there, else in the sidebar.
    private var spotOfSelectedTab: Renaming? {
        selectedTab.map { Renaming(tab: $0, place: isQuickTerminal || app.settings.showTabBar ? .strip : .sidebar) }
    }

    /// Tabs › Rename Tab…: the selected tab's name field comes up.
    func renameSelectedTab() {
        if let spot = spotOfSelectedTab { renaming = spot }
    }

    /// Tabs › Choose Tab Icon…: the selected tab's icon picker comes up.
    func chooseIconOfSelectedTab() {
        if let spot = spotOfSelectedTab { pickingIcon = spot }
    }
    /// A busy tab the person asked to close, waiting for their answer.
    var closing: TabModel?
    /// A busy pane (one of several in its tab) the person asked to close, waiting for their answer.
    var closingPane: PaneModel?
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
    var isPresenting: Bool { sheet != nil || closing != nil || closingPane != nil }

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

    /// Whether the "close this busy pane?" question is up.
    var isAskingToClosePane: Bool {
        get { closingPane != nil }
        set { if !newValue { closingPane = nil } }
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

    /// What a tab asks of the window it is in.
    private func adopt(_ tab: TabModel) {
        tab.onEmpty = { [weak self, weak tab] in
            if let self, let tab { self.remove(tab) }
        }
        tab.onConnect = { [weak self] request in
            self?.present(.connect(request))
        }
    }

    @discardableResult
    func newTab(on host: HostModel) -> TabModel {
        // Next to a tab on this Mac, start in its folder. (Another machine's folder is only
        // known once the backend runs there.)
        let cwd = selectedTab.flatMap { $0.host.id == host.id && host.isLocal ? $0.pane.cwd : nil }
        let tab = TabModel(host: host, cwd: cwd)
        adopt(tab)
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
            askAboutUnsavedFile(in: tab)
        case .askAboutProgram:
            closing = tab
        case .close:
            close(tab)
        }
    }

    /// Close one pane of the selected tab, asking first when that would lose something.
    /// The tab's only pane is the tab: it is asked about as one.
    func requestClose(_ pane: PaneModel, of tab: TabModel) {
        guard tab.panes.count > 1 else { return requestClose(tab) }
        switch Self.closeStep(unsavedFile: pane.session?.isEdited == true, busy: pane.isBusy, confirmsBusy: app.settings.confirmCloseBusy) {
        case .askAboutFile:
            tab.focus(pane)
            pane.session?.requestClose()
        case .askAboutProgram:
            closingPane = pane
        case .close:
            tab.close(pane)
        }
    }

    /// The answer to "close this busy pane?" was yes.
    func close(_ pane: PaneModel) {
        closingPane = nil
        tabs.first { $0.panes.contains(pane) }?.close(pane)
    }

    /// Show the tab's file with changes that aren't saved, and ask about it.
    private func askAboutUnsavedFile(in tab: TabModel) {
        guard let pane = tab.paneWithUnsavedFile else { return }
        tab.focus(pane)
        pane.session?.requestClose()
    }

    /// What ⌘W closes: whatever is over the pane that has the keyboard, topmost first, then
    /// the pane (and with the last pane, the tab).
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
            requestClose(pane, of: tab)
        }
    }

    /// Close Window: a file with changes that aren't saved asks first, and the window stays.
    /// False when no tab has one, and the window can go.
    func askAboutUnsavedFile() -> Bool {
        guard let tab = tabs.first(where: \.hasUnsavedFile) else { return false }
        selectedTab = tab
        askAboutUnsavedFile(in: tab)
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
        tab.stop()
        remove(tab)

    }

    /// The window is going away: every shell in it ends.
    func closeAll() {
        for tab in tabs { tab.stop() }
        tabs = []
        selectedTab = nil
    }

    // MARK: Dragging tabs

    /// The order of a window's tabs once one has been dropped: beside another tab of its
    /// machine it goes just before or just after that tab; anywhere else (another machine's
    /// tab, empty room) it goes to the end of its machine's tabs, which stay together.
    /// - Parameters:
    ///   - tabs: the tabs in order, each with the machine it is on, the dropped one among them or not.
    ///   - target: the tab it was dropped beside; nil for the bar's or the sidebar's empty room.
    ///   - after: just after the target, not just before it.
    nonisolated static func order<ID: Equatable>(of tabs: [(id: ID, host: String)], dropping dropped: (id: ID, host: String),
                                                 beside target: ID?, after: Bool = false) -> [ID] {
        // (Dropped beside itself: it stays where it is.)
        if target == dropped.id { return tabs.map(\.id) }
        let rest = tabs.filter { $0.id != dropped.id }
        var ids = rest.map(\.id)
        if let target, let to = rest.firstIndex(where: { $0.id == target }), rest[to].host == dropped.host {
            ids.insert(dropped.id, at: after ? to + 1 : to)
        } else if let last = rest.lastIndex(where: { $0.host == dropped.host }) {
            ids.insert(dropped.id, at: last + 1)
        } else {
            ids.append(dropped.id)
        }
        return ids
    }

    /// A tab was dropped in this window, beside one of its tabs or on empty room: it moves
    /// there, from wherever it was (this window, another one, the Quick Terminal), with
    /// everything that runs in it.
    func drop(_ id: UUID, beside target: TabModel?, after: Bool = false) {
        insertion = nil
        guard let (tab, source) = app.tab(id) else { return }
        let order = Self.order(of: tabs.map { ($0.id, $0.host.id) }, dropping: (tab.id, tab.host.id), beside: target?.id, after: after)
        if source !== self {
            source.remove(tab)
            adopt(tab)
            isEmpty = false
        }
        let all = tabs.filter { $0 != tab } + [tab]
        tabs = order.compactMap { id in all.first { $0.id == id } }
        selectedTab = tab
    }

    private func remove(_ tab: TabModel) {
        guard let i = tabs.firstIndex(of: tab) else { return }
        tabs.remove(at: i)
        if renaming?.tab == tab { renaming = nil }
        if pickingIcon?.tab == tab { pickingIcon = nil }
        if selectedTab == tab { selectedTab = tabs.isEmpty ? nil : tabs[min(i, tabs.count - 1)] }
        if tabs.isEmpty { isEmpty = true }
    }
}

/// Everything the app shares between windows: the hosts, settings, the open
/// windows and which of them the menu's commands act on.
@MainActor
@Observable
final class AppModel {
    /// The machines tabs can be opened on: this Mac, then the hosts on Swiftty's list that
    /// the ssh config knows.
    private(set) var hosts: [HostModel]
    /// The hosts on Swiftty's list that the ssh config no longer names. They are offered
    /// nowhere until their entry is back.
    private(set) var missingHosts: [MissingHost] = []
    /// What the ssh config names that is not on Swiftty's list: what Add Host offers.
    private(set) var unlistedHosts: [SSHConfig.Entry] = []
    let local: HostModel
    let settings: AppSettings

    /// The normal windows that are open, in the order they opened.
    private(set) var windows: [WindowState] = []
    /// The window (or the Quick Terminal) that last said it has the keyboard. Nil while
    /// none does (Settings is in front, another app is active). The menu's commands don't
    /// act on this directly: see `commandTarget`.
    private(set) var activeWindowState: WindowState?
    /// The Quick Terminal, from the moment the app has launched.
    var quick: QuickTerminalController?
    /// How this launch began (from the moment the app has launched).
    var launch: LaunchPlan?
    /// A first window is wanted that SwiftUI won't open by itself (a login launch that
    /// should show one): the menu bar item opens it, and sets this back.
    var wantsFirstWindow = false
    /// Swiftty as a login item.
    let loginItem = LoginItem()

    /// The ssh configuration hosts are read from and written to.
    let sshConfig: SSHConfig

    /// - Parameters:
    ///   - settings: the app's preferences (ones of their own in tests).
    ///   - sshConfig: the ssh configuration (one in a scratch folder in tests).
    init(settings: AppSettings = .shared, sshConfig: SSHConfig = SSHConfig()) {
        self.settings = settings
        self.sshConfig = sshConfig
        let local = HostModel()
        self.local = local
        hosts = [local]
        refreshHosts()
    }

    // MARK: Hosts

    func host(_ id: String) -> HostModel? { hosts.first { $0.id == id } }

    /// A host on Swiftty's list whose ssh config entry is gone.
    struct MissingHost: Identifiable, Equatable {
        var name: String
        /// Its entry is still in Swiftty's own file, which the ssh config no longer
        /// includes: including the file again brings the host back.
        var canBeIncludedAgain: Bool
        var id: String { name }
    }

    /// Read the hosts again: Swiftty's list, against what the ssh config names now.
    /// Hosts already known keep their model, so open tabs and what's known about them stay.
    func refreshHosts() {
        let entries = sshConfig.hosts()
        var list = [local]
        var missing: [MissingHost] = []
        var detached: Set<String>?
        for name in settings.hostList {
            guard let entry = entries.first(where: { $0.alias == name }) else {
                // (Swiftty's own file is read only when a host is missing.)
                let own = detached ?? Set(sshConfig.ownHosts().map(\.alias))
                detached = own
                missing.append(MissingHost(name: name, canBeIncludedAgain: own.contains(name)))
                continue
            }
            if let known = host(HostModel.id(of: name)), known.address == entry.address, known.entryIsSwifttys == entry.isOwn {
                list.append(known)
            } else {
                list.append(HostModel(name: name, address: entry.address, entryIsSwifttys: entry.isOwn))
            }
        }
        let unlisted = entries.filter { !settings.hostList.contains($0.alias) }
        if list.count != hosts.count || !zip(list, hosts).allSatisfy({ $0 === $1 }) { hosts = list }
        if missing != missingHosts { missingHosts = missing }
        if unlisted != unlistedHosts { unlistedHosts = unlisted }
    }

    /// Put a host the ssh config names on Swiftty's list.
    func addHost(_ name: String) throws(HostError) {
        guard !settings.hostList.contains(name) else { throw HostError(message: "“\(name)” is already in the list.") }
        guard sshConfig.hosts().contains(where: { $0.alias == name }) else {
            throw HostError(message: "Your ssh config has no host named “\(name)”.")
        }
        settings.hostList.append(name)
        refreshHosts()
    }

    /// Set up a host the ssh config doesn't know yet: its entry is written into the ssh
    /// config (Swiftty's file of it), and it goes on the list.
    /// - Parameters:
    ///   - connectTo: `host`, `user@host` or `user@host:port`.
    ///   - name: the name to give it; the host's own when empty.
    /// - Returns: the name the host is listed by.
    @discardableResult
    func addNewHost(connectTo: String, name: String) throws(HostError) -> String {
        let host = try SSHConfig.NewHost(connectTo: connectTo, name: name)
        try sshConfig.add(host)
        // (A name left on the list from an entry that has since gone is this host now.)
        if !settings.hostList.contains(host.alias) { settings.hostList.append(host.alias) }
        refreshHosts()
        return host.alias
    }

    /// Set up a host the ssh config doesn't know yet, for which the person has a password
    /// and no key: Swiftty makes a key for it, installs it there (signing in with the
    /// password once), writes the host into the ssh config and puts it on the list.
    /// - Parameter approved: the host key the person agreed to, after `unknownHost` was thrown.
    /// - Returns: the name the host is listed by.
    @discardableResult
    func addNewHost(connectTo: String, name: String, password: String, approved: HostKey?) async throws(PasswordSignIn.Failure) -> String {
        let host: SSHConfig.NewHost
        do {
            host = try SSHConfig.NewHost(connectTo: connectTo, name: name)
        } catch {
            throw .failed(error.message)
        }
        let written = try await KeySetup(config: sshConfig).run(host, password: password, approved: approved)
        if !settings.hostList.contains(written.alias) { settings.hostList.append(written.alias) }
        refreshHosts()
        return written.alias
    }

    /// A machine to open a tab on this once: nothing is written, and it goes on no list.
    /// With a password, Swiftty signs in first and keeps that connection for the tab, so
    /// ssh doesn't ask in the tab; without one, ssh asks there as it always does.
    func visit(connectTo: String, password: String, approved: HostKey?) async throws(PasswordSignIn.Failure) -> HostModel {
        let host: SSHConfig.NewHost
        do {
            // (The name is not used: any that is allowed will do.)
            host = try SSHConfig.NewHost(connectTo: connectTo, name: "visit")
        } catch {
            throw .failed(error.message)
        }
        if !password.isEmpty {
            try await PasswordSignIn(destination: host.destination, password: password, approved: approved)
                .run(connection: SSH.options(interactive: true), command: "true")
        }
        // (A host that is on the list is that host, also when visited.)
        return self.host(HostModel.id(of: host.destination)) ?? HostModel(visiting: host.destination)
    }

    /// Take a host off Swiftty's list. Its open tabs keep running, and its ssh config
    /// entry stays: Add Host offers it again.
    func removeHost(_ name: String) {
        settings.hostList.removeAll { $0 == name }
        refreshHosts()
    }

    /// Take a host off Swiftty's list and delete the ssh config entry Swiftty wrote for it.
    /// (Entries in the person's own files are never deleted.)
    func removeHostAndEntry(_ name: String) throws(HostError) {
        settings.hostList.removeAll { $0 == name }
        defer { refreshHosts() }
        try sshConfig.delete(name)
    }

    /// Bring Swiftty's own file back into the ssh config, for the hosts in it that went
    /// missing when its `Include` line was taken out.
    func includeOwnHostsAgain() throws(HostError) {
        defer { refreshHosts() }
        do {
            try sshConfig.includeOwnFile()
        } catch {
            throw HostError(message: "Your ssh config couldn't be changed. (\(error.localizedDescription))")
        }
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
    /// A tab by its id, and the window (or the Quick Terminal) it is in.
    func tab(_ id: UUID) -> (TabModel, WindowState)? {
        for state in windows + [quick?.state].compactMap({ $0 }) {
            if let tab = state.tabs.first(where: { $0.id == id }) { return (tab, state) }
        }
        return nil
    }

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

    /// Swiftty can leave the Dock while no normal window is open: its menu bar item (and
    /// the Quick Terminal's hotkey) are the way back, and the next window brings the icon back.
    nonisolated static func hidesDockIcon(windowCount: Int, hideDockWithoutWindows: Bool) -> Bool {
        windowCount == 0 && hideDockWithoutWindows
    }

    var hidesDockIcon: Bool {
        Self.hidesDockIcon(windowCount: windows.count, hideDockWithoutWindows: settings.hideDockWithoutWindows)
    }
}
