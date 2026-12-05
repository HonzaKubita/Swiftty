import AppKit
import SwiftUI

@main
struct SwifttyApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup(id: "main") {
            TerminalWindowView()
                .environment(model)
                .frame(minWidth: 560, minHeight: 340)
                .onAppear { appDelegate.attach(model) }
        }
        .defaultSize(width: 1080, height: 720)
        .restorationBehavior(.disabled)
        .commands {
            SwifttyCommands(model: model)
        }

        Settings {
            SettingsView().environment(model)
        }

        Window("About Swiftty", id: "about") {
            AboutView().environment(model)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .restorationBehavior(.disabled)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private(set) var model: AppModel?
    private(set) var quick: QuickTerminalController?
    private var keyMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if Bundle.main.bundleIdentifier == nil {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate()
        }
        NSWindow.allowsAutomaticWindowTabbing = false
        // ⌘W closes the current tab (and its shell). With no tabs left, it closes the window.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                .subtracting([.numericPad, .function, .capsLock])
            // The Quick Terminal is a panel outside SwiftUI's scenes, so the menu's tab
            // commands don't see it: handle their shortcuts for it here.
            // ⌘⇧T: pick the host for a new tab, in whichever window has the keyboard.
            if flags == [.command, .shift], event.charactersIgnoringModifiers?.lowercased() == "t",
               let window = NSApp.keyWindow, !window.isSheet, window.attachedSheet == nil,
               MainActor.assumeIsolated({ () -> Bool in
                   guard let state = window is QuickPanel ? self?.quick?.state : self?.model?.state(for: window) else { return false }
                   state.pickingHost.toggle()
                   return true
               }) {
                return nil
            }
            if NSApp.keyWindow is QuickPanel, flags.contains(.command),
               MainActor.assumeIsolated({ self?.quickTabShortcut(event, flags: flags) ?? false }) {
                return nil
            }
            guard flags == .command, event.charactersIgnoringModifiers == "w",
                  let window = NSApp.keyWindow, !window.isSheet, window.attachedSheet == nil
            else { return event }
            let handled = MainActor.assumeIsolated { () -> Bool in
                let state = window is QuickPanel ? self?.quick?.state : self?.model?.state(for: window)
                guard let state, let tab = state.selectedTab else { return false }
                state.requestClose(tab)
                return true
            }
            return handled ? nil : event
        }
    }

    /// ⌘T, ⌘⇧[ / ⌘⇧], ⌘1…9 in the Quick Terminal.
    @MainActor
    private func quickTabShortcut(_ event: NSEvent, flags: NSEvent.ModifierFlags) -> Bool {
        guard let state = quick?.state, let key = event.charactersIgnoringModifiers?.lowercased() else { return false }
        switch (flags, key) {
        case (.command, "t"):
            state.newTab()
        case ([.command, .shift], "]"), ([.command, .shift], "}"):
            state.selectTab(offset: 1)
        case ([.command, .shift], "["), ([.command, .shift], "{"):
            state.selectTab(offset: -1)
        case (.command, "."):
            state.selectedTab?.pane.stop(.terminate)
        case ([.command, .option], "."):
            state.selectedTab?.pane.stop(.kill)
        case (.command, let digit) where digit.count == 1 && ("1"..."9").contains(digit):
            state.selectTab(index: Int(digit)! - 1)
        default:
            return false
        }
        return true
    }

    /// Called once the SwiftUI app has its model.
    @MainActor
    func attach(_ model: AppModel) {
        guard self.model == nil else { return }
        self.model = model
        _ = Updater.shared
        quick = QuickTerminalController(app: model)
        model.onWindowCountChange = { [weak self] count in self?.updateDockPresence(windowCount: count) }
        #if DEBUG
        if ProcessInfo.processInfo.environment["SWIFTTY_DEBUG_QUICK"] != nil {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(4))
                self.quick?.toggle()
                // SWIFTTY_DEBUG_QUICK=keys: press ⌘T then ⌘W in it, logging the tab count.
                guard ProcessInfo.processInfo.environment["SWIFTTY_DEBUG_QUICK"] == "keys" else { return }
                @MainActor func log(_ step: String) {
                    FileHandle.standardError.write(Data("QUICK \(step): tabs=\(self.quick?.state?.tabs.count ?? -1)\n".utf8))
                }
                @MainActor func press(_ key: String, code: UInt16) {
                    guard let window = NSApp.keyWindow, let e = NSEvent.keyEvent(
                        with: .keyDown, location: .zero, modifierFlags: .command, timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil, characters: key,
                        charactersIgnoringModifiers: key, isARepeat: false, keyCode: code) else { return }
                    NSApp.postEvent(e, atStart: false)
                }
                try? await Task.sleep(for: .seconds(3)); log("shown")
                press("t", code: 0x11)
                try? await Task.sleep(for: .seconds(3)); log("after cmd-T")
                press("w", code: 0x0D)
                try? await Task.sleep(for: .seconds(3)); log("after cmd-W")
            }
        }
        // SWIFTTY_DEBUG_SETTINGS=plugins: open Settings on that tab.
        if ProcessInfo.processInfo.environment["SWIFTTY_DEBUG_SETTINGS"] != nil {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(3))
                NSApp.activate()
                // ⌘, through the menu, as a user would.
                if let e = NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: .command, timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: NSApp.keyWindow?.windowNumber ?? 0, context: nil, characters: ",",
                    charactersIgnoringModifiers: ",", isARepeat: false, keyCode: 0x2B) {
                    NSApp.postEvent(e, atStart: false)
                }
            }
        }
        // SWIFTTY_DEBUG_HOST_PICKER: press ⌘⇧T in the front window; "=open" then presses
        // Return and ⌘W, logging the tab count.
        if let mode = ProcessInfo.processInfo.environment["SWIFTTY_DEBUG_HOST_PICKER"] {
            Task { @MainActor in
                @MainActor func press(_ key: String, code: UInt16, flags: NSEvent.ModifierFlags) {
                    guard let e = NSEvent.keyEvent(
                        with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: NSApp.keyWindow?.windowNumber ?? 0, context: nil, characters: key,
                        charactersIgnoringModifiers: key, isARepeat: false, keyCode: code) else { return }
                    NSApp.postEvent(e, atStart: false)
                }
                @MainActor func log(_ step: String) {
                    let state = NSApp.keyWindow.flatMap { model.state(for: $0) }
                    FileHandle.standardError.write(Data("PICKER \(step): tabs=\(state?.tabs.count ?? -1) picking=\(state?.pickingHost ?? false)\n".utf8))
                }
                try? await Task.sleep(for: .seconds(4))
                NSApp.activate()
                press("t", code: 0x11, flags: [.command, .shift])
                guard mode == "open" else { return }
                try? await Task.sleep(for: .seconds(2)); log("shown")
                press("\r", code: 0x24, flags: [])
                try? await Task.sleep(for: .seconds(3)); log("after return")
                press("w", code: 0x0D, flags: .command)
                try? await Task.sleep(for: .seconds(3)); log("after cmd-W")
            }
        }
        DebugDriver.start(model: model)
        // SWIFTTY_DEBUG_STARTUP_FILE=<seconds>: choose Shell › Startup File… after that long.
        if let after = ProcessInfo.processInfo.environment["SWIFTTY_DEBUG_STARTUP_FILE"].flatMap(Double.init) {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(after))
                NotificationCenter.default.post(name: .showStartupFile, object: nil)
            }
        }
        // SWIFTTY_DEBUG_TABS=<n>[:<line>]: once the first tab is live, open n more on its
        // host, run the line in each (default `sleep 300`), then close the first of them.
        if let spec = ProcessInfo.processInfo.environment["SWIFTTY_DEBUG_TABS"] {
            Task { @MainActor in
                @MainActor func log(_ text: String) { FileHandle.standardError.write(Data("TABS \(text)\n".utf8)) }
                @MainActor func live(_ pane: PaneModel, within seconds: Int) async -> Bool {
                    for _ in 0..<(seconds * 20) where pane.status != .live { try? await Task.sleep(for: .milliseconds(50)) }
                    return pane.status == .live
                }
                let parts = spec.split(separator: ":", maxSplits: 1)
                let count = Int(parts.first ?? "") ?? 1, line = parts.count > 1 ? String(parts[1]) : "sleep 300"
                try? await Task.sleep(for: .seconds(2))
                guard let window = NSApp.windows.first(where: { model.state(for: $0) != nil }),
                      let state = model.state(for: window), let first = state.selectedTab else { return }
                log("first tab live=\(await live(first.pane, within: 60)) remote=\(first.pane.isRemote)")
                var opened: [TabModel] = []
                for number in 1...max(count, 1) {
                    let started = Date()
                    let tab = state.newTab(on: first.host)
                    opened.append(tab)
                    let isLive = await live(tab.pane, within: 30)
                    let took = Int(Date().timeIntervalSince(started) * 1000)
                    try? await Task.sleep(for: .milliseconds(300))   // its view sizes the terminal
                    tab.pane.submit(line) { accepted in
                        log("tab \(number): live=\(isLive) after \(took) ms remote=\(tab.pane.isRemote) cwd=\(tab.pane.cwd) ran=\(accepted)")
                    }
                }
                try? await Task.sleep(for: .seconds(3))
                if let tab = opened.first { state.close(tab) }
                log("closed one: tabs=\(state.tabs.count)")
            }
        }
        // SWIFTTY_DEBUG_TAB_CLICK: open a second tab, click the first tab's chip in the
        // toolbar, and log how long the click takes to select it.
        if ProcessInfo.processInfo.environment["SWIFTTY_DEBUG_TAB_CLICK"] != nil {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(4))
                NSApp.activate()
                guard let window = NSApp.windows.first(where: { model.state(for: $0) != nil }),
                      let state = model.state(for: window) else { return }
                window.makeKeyAndOrderFront(nil)
                state.newTab()
                try? await Task.sleep(for: .seconds(2))
                for round in 1...3 {
                    // Tabs share the toolbar equally: aim at the middle of the one that isn't selected.
                    let target = state.tabs[state.selectedTab == state.tabs[0] ? 1 : 0]
                    let left = window.frame.width * (target == state.tabs[0] ? 0.38 : 0.76)
                    let point = NSPoint(x: left, y: window.frame.height - 26)
                    let started = Date()
                    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                        if let e = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                      windowNumber: window.windowNumber, context: nil, eventNumber: round, clickCount: 1, pressure: 1) {
                            NSApp.postEvent(e, atStart: false)
                        }
                    }
                    var waited = 0
                    while state.selectedTab != target, waited < 300 { try? await Task.sleep(for: .milliseconds(10)); waited += 1 }
                    let took = Int(Date().timeIntervalSince(started) * 1000)
                    FileHandle.standardError.write(Data("TABCLICK \(round): \(state.selectedTab == target ? "selected after \(took) ms" : "not selected")\n".utf8))
                    try? await Task.sleep(for: .seconds(1))
                }
            }
        }
        if ProcessInfo.processInfo.environment["SWIFTTY_DEBUG_CLOSE_WINDOWS"] != nil {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(6))
                for w in NSApp.windows where !(w is QuickPanel) && w.isVisible { w.performClose(nil) }
            }
        }
        #endif
    }

    /// With the quick terminal on, Swiftty leaves the Dock when its last normal window closes;
    /// the hotkey keeps working, and the next window brings the Dock icon back.
    @MainActor
    private func updateDockPresence(windowCount: Int) {
        guard let model else { return }
        let hide = windowCount == 0 && model.settings.quickTerminalEnabled && model.settings.hideDockWithoutWindows
        let policy: NSApplication.ActivationPolicy = hide ? .accessory : .regular
        guard NSApp.activationPolicy() != policy else { return }
        NSApp.setActivationPolicy(policy)
        if !hide { NSApp.activate() }
    }

    /// ~/.ssh/config may have changed while the person was elsewhere.
    func applicationDidBecomeActive(_ notification: Notification) {
        MainActor.assumeIsolated { model?.refreshHosts() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Quitting ends every shell: ask first when commands are still running.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            guard let model, model.settings.confirmCloseBusy else { return .terminateNow }
            let busy = model.busyTabCount
            guard busy > 0 else { return .terminateNow }
            let alert = NSAlert()
            alert.messageText = "Quit Swiftty?"
            alert.informativeText = busy == 1
                ? "A command is still running in one tab. Quitting ends it."
                : "Commands are still running in \(busy) tabs. Quitting ends them."
            alert.addButton(withTitle: "Quit")
            alert.addButton(withTitle: "Cancel")
            return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
        }
    }
}

struct SwifttyCommands: Commands {
    let model: AppModel
    @FocusedValue(\.windowState) private var state
    @Environment(\.openWindow) private var openWindow

    /// The selected pane of the window with the keyboard.
    private var keyPane: PaneModel? {
        (state ?? model.state(for: NSApp.keyWindow))?.selectedTab?.pane
    }

    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("About Swiftty") { openWindow(id: "about") }
            if Updater.shared.isAvailable {
                Button("Check for Updates…") { Updater.shared.checkForUpdates() }
                    .disabled(!Updater.shared.canCheckForUpdates)
            }
        }
        CommandGroup(replacing: .newItem) {
            Button("New Window") { openWindow(id: "main") }
            .keyboardShortcut("n")
            Button("New Tab") { state?.newTab() }
                .keyboardShortcut("t")
                .disabled(state == nil)
            Button("New Tab on…") { state?.pickingHost = true }
                .keyboardShortcut("t", modifiers: [.command, .shift])
                .disabled(state == nil)
            Divider()
            Button("Show Quick Terminal") {
                (NSApp.delegate as? AppDelegate)?.quick?.toggle()
            }
            .disabled(!model.settings.quickTerminalEnabled)
        }
        CommandGroup(replacing: .help) {
            Button("What's New in Swiftty") { NotificationCenter.default.post(name: .showWhatsNew, object: nil) }
            Button("Welcome to Swiftty") { NotificationCenter.default.post(name: .showWelcome, object: nil) }
        }
        CommandMenu("Shell") {
            let pane = state?.selectedTab?.pane
            Button("Run in \(pane?.context.shellName ?? "zsh")") { if let pane { pane.submit(pane.promptText, inShell: true) } }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(pane == nil || pane?.shellState != .prompt)
            Button("Show Variables") { pane?.showingEnvironment.toggle() }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(pane == nil)
            Button("Startup File…") { NotificationCenter.default.post(name: .showStartupFile, object: nil) }
                .disabled(pane == nil)
            Button("Show All of the Last Output") { pane?.viewing = pane?.lastFinished }
                .keyboardShortcut("o", modifiers: [.command, .shift])
                .disabled(pane?.lastFinished?.output.isEmpty != false)
            Divider()
            // Always enabled, and the pane is looked up when chosen: the menu doesn't see the
            // window's state while a running program's terminal has the keyboard. With no
            // program running these do nothing.
            Button("Stop Program") { keyPane?.stop(.terminate) }
                .keyboardShortcut(".")
            Button("Kill Program") { keyPane?.stop(.kill) }
                .keyboardShortcut(".", modifiers: [.command, .option])
            Divider()
            Button("Clear") { pane?.clearScreen() }
                .keyboardShortcut("k")
                .disabled(pane == nil)
        }
        CommandMenu("Tabs") {
            Button("Close Tab") { if let t = state?.selectedTab { state?.requestClose(t) } }
                .disabled(state?.selectedTab == nil)
            Divider()
            Button("Show Next Tab") { state?.selectTab(offset: 1) }
                .keyboardShortcut("]", modifiers: [.command, .shift])
            Button("Show Previous Tab") { state?.selectTab(offset: -1) }
                .keyboardShortcut("[", modifiers: [.command, .shift])
            Divider()
            ForEach(1..<10) { i in
                Button("Tab \(i)") { state?.selectTab(index: i - 1) }
                    .keyboardShortcut(KeyEquivalent(Character("\(i)")), modifiers: .command)
            }
        }
    }
}
