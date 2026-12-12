import AppKit
import Observation
import SwiftUI

/// The names SwiftUI knows the app's windows by.
enum WindowID {
    static let main = "main"
    static let about = "about"
    static let whatsNew = "whats-new"
    static let welcome = "welcome"
}

/// Where the program starts. ssh runs Swiftty to answer its questions (see `SSHAskpass`):
/// then one answer is printed and that is all. Otherwise the app starts.
@main
enum Launch {
    static func main() {
        SSHAskpass.answerIfAsked()
        SwifttyApp.main()
    }
}

struct SwifttyApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    private var model: AppModel { appDelegate.model }

    var body: some Scene {
        WindowGroup(id: WindowID.main, for: WindowRequest.self) { $request in
            TerminalWindowView(request: request)
                .environment(model)
                .frame(minWidth: 560, minHeight: 340)
        } defaultValue: {
            WindowRequest()
        }
        .defaultSize(width: 1080, height: 720)
        .restorationBehavior(.disabled)
        // No toolbar: the tabs are in a bar of the window's own (`WindowBar`), up to its top edge.
        .windowStyle(.hiddenTitleBar)
        .commands {
            SwifttyCommands(model: model)
        }

        Settings {
            SettingsView().environment(model)
        }

        // Swiftty in the menu bar, there whether or not a window is open: it stays running
        // after its last window closes, for the Quick Terminal's hotkey, and this is the way
        // back to it (and to Quit) when it has left the Dock. (macOS lets the person hide the
        // item: System Settings › Menu Bar.)
        MenuBarExtra {
            MenuBarMenu(model: model)
        } label: {
            MenuBarLabel(model: model)
        }

        Window("About Swiftty", id: WindowID.about) {
            AboutView().environment(model)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .restorationBehavior(.disabled)

        // Help › What's New in Swiftty. (After an update the notes come up by themselves, as
        // a sheet on the first window.)
        Window("What's New in Swiftty", id: WindowID.whatsNew) {
            WhatsNewView(notes: .carried, version: ReleaseNotes.current)
        }
        .windowResizability(.contentSize)
        .restorationBehavior(.disabled)
        .commandsRemoved()

        // Help › Welcome to Swiftty. (At the first launch it is a sheet on the first window.)
        Window("Welcome to Swiftty", id: WindowID.welcome) {
            OnboardingView().environment(model)
        }
        .windowResizability(.contentSize)
        .restorationBehavior(.disabled)
        .commandsRemoved()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// What the windows share. It is made here and not in a scene: the Quick Terminal and
    /// the Dock icon belong to the app, and start with it whether or not a window is open.
    let model = AppModel()
    private var followingDockPresence: Task<Void, Never>?
    private var followingDockIcon: Task<Void, Never>?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // While this runs, the current Apple Event is the one that launched the app.
        let launch = LaunchPlan(atLogin: LaunchPlan.isLoginLaunch(NSAppleEventManager.shared().currentAppleEvent),
                                loginOpens: model.settings.loginOpens)
        model.launch = launch
        model.wantsFirstWindow = launch.opensWindowItself
        if Bundle.main.bundleIdentifier == nil {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate()
        }
        NSWindow.allowsAutomaticWindowTabbing = false
        // A held key repeats instead of offering accented letters. The terminal takes part in
        // the system's text input, so macOS would otherwise show its accent menu for a held
        // `l` or `e`: that breaks held keys in programs like vim, and what the menu inserts
        // means nothing to a terminal. It is one setting for the whole app, so the prompt
        // loses the accent menu too. (A default, not a stored value: `defaults write` with
        // ApplePressAndHoldEnabled still turns it back on.)
        UserDefaults.standard.register(defaults: ["ApplePressAndHoldEnabled": false])
        Updater.shared.start()
        model.quick = QuickTerminalController(app: model)
        followDockPresence(firstWindowComes: launch.firstWindowComes)
        followDockIcon()
        #if DEBUG
        DebugDriver.start(model: model)
        #endif
    }

    /// Swiftty leaves the Dock when its last normal window closes (if the settings say so)
    /// and comes back with the next one, or when a setting changes.
    ///
    /// - Parameter firstWindowComes: a window is on its way at launch. How things are at
    ///   launch is then left alone; with none coming (started at login, to the menu bar
    ///   only), Swiftty leaves the Dock straight away when the setting says so.
    private func followDockPresence(firstWindowComes: Bool) {
        let model = model
        followingDockPresence = Task {
            for await hide in Observations({ model.hidesDockIcon }).dropFirst(firstWindowComes ? 1 : 0) {
                let policy: NSApplication.ActivationPolicy = hide ? .accessory : .regular
                guard NSApp.activationPolicy() != policy else { continue }
                NSApp.setActivationPolicy(policy)
                if !hide { NSApp.activate() }
            }
        }
    }

    /// The Dock shows the icon chosen in Settings › Icons.
    private func followDockIcon() {
        let settings = model.settings
        followingDockIcon = Task {
            for await style in Observations({ settings.dockIcon }) {
                NSApp.applicationIconImage = style.dockImage
            }
        }
    }

    /// ~/.ssh/config may have changed while the person was elsewhere, and so may Login Items
    /// in System Settings.
    func applicationDidBecomeActive(_ notification: Notification) {
        model.refreshHosts()
        model.loginItem.refresh()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Quitting ends every shell and closes every open file: ask first when commands are
    /// still running, or a file has changes that aren't saved.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let warning = model.quitWarning else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Quit Swiftty?"
        alert.informativeText = warning
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }
}

/// The menu bar. Every command acts on `model.commandTarget`: the window, or the Quick
/// Terminal, that has the keyboard and nothing up over it.
///
/// Each group's items are a view of their own, which reads the model for its titles and
/// for what is enabled. The system brings a menu up to date when it is about to be shown
/// or searched for a shortcut, not at every change, so an item may still hold what an
/// earlier evaluation gave it: every action therefore asks the model again for its target
/// when it runs, and never uses one it captured.
struct SwifttyCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandGroup(replacing: .appInfo) { AppInfoCommands() }
        CommandGroup(replacing: .newItem) { NewItemCommands(model: model) }
        // In place of the system's Close (⌘W closes a tab here, not the window).
        CommandGroup(replacing: .saveItem) { CloseCommands(model: model) }
        CommandGroup(replacing: .help) { HelpCommands() }
        CommandMenu("Shell") { ShellCommands(model: model) }
        CommandMenu("Tabs") { TabCommands(model: model) }
        CommandMenu("Panes") { PaneCommands(model: model) }
    }
}

/// The menu of Swiftty's menu bar item.
private struct MenuBarMenu: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Button("New Window") {
            openWindow(id: WindowID.main, value: WindowRequest())
            // The menu bar item works while another app is in front: the window comes up front.
            NSApp.activate()
        }
        Button("Show Quick Terminal") { model.quick?.toggle() }
            .disabled(!model.settings.quickTerminalEnabled)
        Divider()
        Button("Settings…") {
            openSettings()
            NSApp.activate()
        }
        Divider()
        Button("Quit Swiftty") { NSApp.terminate(nil) }
    }
}

/// The menu bar item's icon, the arrow of the app's icon. It is there from launch, whether or not a window is open, so
/// it also opens the first window of a login launch that should show one: SwiftUI opens
/// none by itself then, and a window can only be asked for from a view.
private struct MenuBarLabel: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Image(nsImage: model.settings.menuBarIcon.image())
            .onChange(of: model.wantsFirstWindow, initial: true) { _, wanted in
                guard wanted else { return }
                model.wantsFirstWindow = false
                openWindow(id: WindowID.main, value: WindowRequest())
            }
    }
}

private struct AppInfoCommands: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("About Swiftty") { openWindow(id: WindowID.about) }
        if Updater.shared.isAvailable {
            Button("Check for Updates…") { Updater.shared.checkForUpdates() }
                .disabled(!Updater.shared.canCheckForUpdates)
        }
    }
}

private struct NewItemCommands: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let hasTarget = model.commandTarget != nil
        Button("New Window") { openWindow(id: WindowID.main, value: WindowRequest()) }
            .shortcut(.newWindow, in: model.settings)
        Button("New Tab") { model.commandTarget?.newTab() }
            .shortcut(.newTab, in: model.settings)
            .disabled(!hasTarget)
        Button("New Tab on…") { model.commandTarget?.pickingHost.toggle() }
            .shortcut(.newTabOn, in: model.settings)
            .disabled(!hasTarget)
        Divider()
        Button("Show Quick Terminal") { model.quick?.toggle() }
            .shortcut(.quickTerminal, in: model.settings)
            .disabled(!model.settings.quickTerminalEnabled)
    }
}

private struct CloseCommands: View {
    let model: AppModel

    var body: some View {
        // ⌘W closes what is in front: in a window with tabs, what is open over the tab and
        // then the tab (asking when that would lose something); else the window that has
        // the keyboard (Settings, About). Under a sheet it does nothing.
        Button(closesPane ? "Close Pane" : closesTab ? "Close Tab" : "Close") {
            switch model.closeTarget {
            case .front(let state): state.closeFront()
            case .keyWindow: closeKeyWindow()
            case .nothing: break
            }
        }
        .shortcut(.close, in: model.settings)
        .disabled(isBlocked)
        Button("Close Window") {
            switch model.closeTarget {
            case .front(let state) where state.isQuickTerminal: model.quick?.hide()
            // A file with changes that aren't saved asks first, and the window stays.
            case .front(let state): if !state.askAboutUnsavedFile() { closeKeyWindow() }
            case .keyWindow: closeKeyWindow()
            case .nothing: break
            }
        }
        .shortcut(.closeWindow, in: model.settings)
        .disabled(isBlocked)
    }

    /// The tab in front has several panes: ⌘W closes the one with the keyboard.
    private var closesPane: Bool {
        if case .front(let state) = model.closeTarget { (state.selectedTab?.panes.count ?? 0) > 1 } else { false }
    }

    private var closesTab: Bool {
        if case .front = model.closeTarget { true } else { false }
    }

    private var isBlocked: Bool {
        if case .nothing = model.closeTarget { true } else { false }
    }

    /// What the system's own Close item does: the action goes to whichever window has the keyboard.
    private func closeKeyWindow() {
        NSApp.sendAction(#selector(NSWindow.performClose(_:)), to: nil, from: nil)
    }
}

private struct HelpCommands: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("What's New in Swiftty") { openWindow(id: WindowID.whatsNew) }
        Button("Welcome to Swiftty") { openWindow(id: WindowID.welcome) }
    }
}

private struct ShellCommands: View {
    let model: AppModel

    /// The selected tab of the window the commands act on, as it is when asked.
    private var pane: PaneModel? { model.commandTarget?.selectedTab?.pane }

    var body: some View {
        let state = model.commandTarget
        let shown = state?.selectedTab?.pane
        Button("Run in \(shown?.context.shellName ?? "zsh")") { pane?.submitPrompt(inShell: true) }
            .shortcut(.runInShell, in: model.settings)
            .disabled(shown?.shellState != .prompt)
        Button("Show Variables") { pane?.showingEnvironment.toggle() }
            .shortcut(.showVariables, in: model.settings)
            .disabled(shown == nil)
        Button("Browse Files") { pane?.toggleBrowser() }
            .shortcut(.browseFiles, in: model.settings)
            .disabled(shown?.canToggleBrowser != true)
        Button("Startup File…") { model.commandTarget?.showStartupFile() }
            .shortcut(.startupFile, in: model.settings)
            .disabled(shown == nil || state?.isQuickTerminal == true)
        Button("Show All of the Last Output") { if let pane { pane.viewing = pane.lastFinished } }
            .shortcut(.showLastOutput, in: model.settings)
            .disabled(shown?.lastFinished?.output.isEmpty != false)
        Button("Find in the Last Output…") { if let pane, let block = pane.lastFinished { pane.find(in: block) } }
            .shortcut(.findInLastOutput, in: model.settings)
            .disabled(shown?.lastFinished?.output.isEmpty != false)
        Divider()
        Button("Minimise Program") { pane?.minimise() }
            .shortcut(.minimise, in: model.settings)
            .disabled(shown?.canMinimise != true)
        Button("Stop Program") { pane?.stop(.terminate) }
            .shortcut(.stop, in: model.settings)
            .disabled(shown?.shellState != .running)
        Button("Kill Program") { pane?.stop(.kill) }
            .shortcut(.kill, in: model.settings)
            .disabled(shown?.shellState != .running)
        Divider()
        Button("Clear") { pane?.clearScreen() }
            .shortcut(.clear, in: model.settings)
            .disabled(shown == nil)
    }
}

private struct TabCommands: View {
    let model: AppModel

    var body: some View {
        let hasTarget = model.commandTarget != nil
        Button("Show Next Tab") { model.commandTarget?.selectTab(offset: 1) }
            .shortcut(.nextTab, in: model.settings)
            .disabled(!hasTarget)
        Button("Show Previous Tab") { model.commandTarget?.selectTab(offset: -1) }
            .shortcut(.previousTab, in: model.settings)
            .disabled(!hasTarget)
        Divider()
        Button("Rename Tab…") { model.commandTarget?.renameSelectedTab() }
            .shortcut(.renameTab, in: model.settings)
            .disabled(!hasTarget)
        Button("Choose Tab Icon…") { model.commandTarget?.chooseIconOfSelectedTab() }
            .shortcut(.tabIcon, in: model.settings)
            .disabled(!hasTarget)
        Toggle("Show Tab Bar", isOn: Bindable(model.settings).showTabBar)
        Divider()
        ForEach(1..<10) { i in
            Button("Tab \(i)") { model.commandTarget?.selectTab(index: i - 1) }
                .keyboardShortcut(KeyEquivalent(Character("\(i)")), modifiers: .command)
                .disabled(!hasTarget)
        }
    }
}

/// A tab's panes: splitting the one that has the keyboard, going from one to the next, and
/// moving the divider between them.
private struct PaneCommands: View {
    let model: AppModel

    /// The selected tab of the window the commands act on, as it is when asked.
    private var tab: TabModel? { model.commandTarget?.selectedTab }

    private static let directions: [(name: String, above: String, direction: SplitDirection, select: MenuCommand, move: MenuCommand)] = [
        ("Left", "on the Left", .left, .paneLeft, .dividerLeft), ("Right", "on the Right", .right, .paneRight, .dividerRight),
        ("Up", "Above", .up, .paneUp, .dividerUp), ("Down", "Below", .down, .paneDown, .dividerDown),
    ]

    var body: some View {
        let shown = model.commandTarget?.selectedTab
        let isSplit = (shown?.panes.count ?? 0) > 1
        Button("Split Right") { tab?.split(.right) }
            .shortcut(.splitRight, in: model.settings)
            .disabled(shown == nil)
        Button("Split Down") { tab?.split(.down) }
            .shortcut(.splitDown, in: model.settings)
            .disabled(shown == nil)
        Button("Split Left") { tab?.split(.left) }
            .shortcut(.splitLeft, in: model.settings)
            .disabled(shown == nil)
        Button("Split Up") { tab?.split(.up) }
            .shortcut(.splitUp, in: model.settings)
            .disabled(shown == nil)
        Divider()
        ForEach(Self.directions, id: \.name) { item in
            Button("Select the Pane \(item.above)") { tab?.focus(item.direction) }
                .shortcut(item.select, in: model.settings)
                .disabled(!isSplit)
        }
        Divider()
        ForEach(Self.directions, id: \.name) { item in
            Button("Move the Divider \(item.name)") { tab?.moveDivider(item.direction) }
                .shortcut(item.move, in: model.settings)
                .disabled(!isSplit)
        }
    }
}
