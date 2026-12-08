#if DEBUG
import AppKit
import Carbon.HIToolbox
import TerminalKit

/// Drives the app from inside, for trying things without a person at the keyboard (debug
/// builds only): SWIFTTY_DEBUG_SCRIPT holds steps separated by ";;". The first step waits
/// for the first window and its tab to be there (unless the launch brings no window: started
/// at login, to the menu bar only). What the steps write goes to the error output, or to the
/// file SWIFTTY_DEBUG_LOG names (for a launch by LaunchServices, which has no error output to
/// read, such as one made to look like a login launch).
///
///     wait 1.5            let that many seconds pass
///     run LINE            run a line in the front tab, as if typed and Return pressed (it needn't
///                         have the keyboard). To run what is on the command line in the shell, as
///                         ⌘Return does: `type LINE` and `key cmd+return`; to move on to the next
///                         thing a name means, as ⌥Tab does: `type LINE` and `key alt+tab`
///     type TEXT           type that text into whatever has the keyboard (\n is Return)
///     complete TEXT       type that text into the front tab's prompt (which has to have the
///                         keyboard) and write the completion list that comes up; nothing is run
///     key cmd+s           press one key, as the keyboard would send it (so menu shortcuts work):
///                         a letter, digit or punctuation mark, or esc, return, tab, delete, up,
///                         down, left, right, space; with cmd, shift, alt (opt), ctrl before it
///     press Save          click the button (or segment) with that title, in any window
///     scroll X Y LINES    turn the scroll wheel over a point of the front window, that many
///                         lines up (or down, when negative)
///     drag X1 Y1 X2 Y2    press at the first point of the front window, move to the second, let go
///     rightclick X Y      a right click at such a point (the menu that opens takes the keys:
///                         `key esc` closes it)
///     click X Y [N]       a real click (N of them in a row: 2 is a double click), at a point
///                         counted from the front window's top left corner
///     look edit           the open file's Edit / View switch ("edit", or anything else for looking)
///     dump                write what has the keyboard, where the front tab says it belongs, and
///                         the buttons and texts on screen to the error output
///     mark NAME           write "MARK NAME" (something outside can wait for it, then take a picture)
///     frame X Y W H       move the front window there (screen points, counted from the bottom left)
///     fullscreen          put the front window into full screen, or take it out, as View › Enter
///                         Full Screen does, and write the window's number (for a picture of
///                         it alone: `screencapture -l NUMBER`)
///     toolbar             write what is in the front window's toolbar, whether it is in full
///                         screen, and its frame
///
/// Steps that go through the app's model instead of the keyboard:
///
///     waitfor CONDITION   go on once it holds (30 seconds at most), writing how long that took:
///                         live · prompt · running · offer · sheet · nosheet · picker · nopicker ·
///                         quick · noquick · plugins · tabs N · selected N · windows N · button TITLE
///                         ("live": the front tab's backend is up. "prompt": the front tab would
///                         take a `run` now: live, at its prompt, and no file or file browser open
///                         over it. "offer": the front tab asks whether to install the backend on
///                         its server; answer with `press Install` or `press Use Its Own Shell`.)
///     state               write the windows, whether Swiftty is in the Dock, the front
///                         window's tabs and what is showing over it
///     minimise            put the front tab's running program on the shelf, as Shell › Minimise Program does
///     rename              open the name field of the first command on the front tab's shelf, as
///                         Rename… in its chip's menu does (`type NAME\n` then names it)
///     restore             bring the first command on the front tab's shelf back into the pane
///     tabs N              open N more tabs on the front tab's host, waiting for each to take a `run`
///     host NAME           open a tab on that host (an ssh destination, on Swiftty's list or not) in the front
///                         window. (With
///                         SWIFTTY_DEBUG_SSH naming a stand-in for ssh, no server is needed.)
///     quick               show or hide the Quick Terminal, as its hotkey does
///     settings PANE       open Settings on a pane, by its title ("Plugins", "Quick Terminal")
///     startupfile         show the startup file's sheet, as Shell › Startup File… does (through
///                         the model, not the menu)
///     addhost             show the Add Host sheet on the front window, as Add Host… in the Hosts menu does
///     install ID          install that plugin from the repository, once its list has loaded
///     sidebar             show or hide the front window's sidebar
///     closewindows        close every normal window
///     login CHOICE        choose what happens at login, as Settings › General does: dontStart,
///                         menuBar or window (this registers the app with macOS for real:
///                         end with `login dontStart`)
///     menubar [TITLE]     click Swiftty's menu bar item, write its icon's size and the items of the menu that opens,
///                         and choose the one with that title (without one, the menu is closed
///                         again). The next step runs once the menu has closed
///
/// What happens is read from the outside: the error output, files, pictures of the window.
@MainActor
enum DebugDriver {
    static func start(model: AppModel) {
        guard let script = ProcessInfo.processInfo.environment["SWIFTTY_DEBUG_SCRIPT"] else { return }
        // SwiftUI only describes its views to accessibility once something asks for it the
        // way an assistive app does.
        for attribute in ["AXEnhancedUserInterface", "AXManualAccessibility"] {
            (NSApp as AnyObject).accessibilitySetValue?(true, forAttribute: NSAccessibility.Attribute(rawValue: attribute))
        }
        _ = logFile   // made now: what an earlier run wrote is gone before this one starts
        let steps = script.components(separatedBy: ";;").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        Task { @MainActor in
            // The app has only just launched: its first window comes a moment later.
            if model.launch?.firstWindowComes != false,
               await wait(seconds: 30, until: { front(model)?.selectedTab != nil }) == nil {
                log("NO WINDOW")
            }
            for step in steps {
                await perform(step, model: model)
                // Let what the step set off happen before the next one.
                try? await Task.sleep(for: .milliseconds(60))
            }
            log("SCRIPT DONE")
        }
    }

    /// The window the steps act on: the one with the keyboard, else the first one.
    private static func front(_ model: AppModel) -> WindowState? {
        model.activeWindowState ?? model.windows.first
    }

    /// The window the steps that act on a window mean: the one with the keyboard, or failing
    /// that (the app isn't in front) the main one, or any normal window that is showing.
    private static var frontWindow: NSWindow? {
        NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first { $0.isVisible && !($0 is NSPanel) }
    }

    private static func perform(_ step: String, model: AppModel) async {
        let word = step.prefix { $0 != " " }
        let rest = String(step.dropFirst(word.count).drop { $0 == " " })
        let pane = front(model)?.selectedTab?.pane
        switch word {
        case "wait":
            try? await Task.sleep(for: .milliseconds(Int((Double(rest) ?? 1) * 1000)))
        case "run":
            guard let pane else { log("RUN \(rest) accepted=false (no tab)"); break }
            pane.submit(rest) { accepted in log("RUN \(rest) accepted=\(accepted)") }
        case "type":
            for character in rest.replacingOccurrences(of: "\\n", with: "\r") { typeCharacter(String(character)) }
        case "complete":
            await complete(rest, in: pane)
        case "key":
            if !key(rest) { log("KEY \(rest) UNKNOWN") }
        case "press":
            log("PRESS \(rest) \(click(rest) ? "ok" : "NOT FOUND")")
        case "dump":
            dump(pane: pane)
        case "look":
            // The Edit / View switch.
            if let session = pane?.session {
                session.mode = rest == "edit" ? .edit : session.lookingMode
            }
        case "click":
            let numbers = rest.split(separator: " ").compactMap { Double($0) }
            if numbers.count >= 2 { click(x: numbers[0], y: numbers[1], count: numbers.count > 2 ? Int(numbers[2]) : 1) }
        case "drag":
            let n = rest.split(separator: " ").compactMap { Double($0) }
            if n.count == 4 { await drag(from: NSPoint(x: n[0], y: n[1]), to: NSPoint(x: n[2], y: n[3])) }
        case "rightclick":
            let numbers = rest.split(separator: " ").compactMap { Double($0) }
            if numbers.count >= 2 { click(x: numbers[0], y: numbers[1], right: true) }
        case "scroll":
            let numbers = rest.split(separator: " ").compactMap { Double($0) }
            if numbers.count == 3 { scroll(x: numbers[0], y: numbers[1], lines: Int32(numbers[2])) }
        case "mark":
            log("MARK \(rest)")
        case "frame":
            let n = rest.split(separator: " ").compactMap { Double($0) }
            if n.count == 4 { frontWindow?.setFrame(NSRect(x: n[0], y: n[1], width: n[2], height: n[3]), display: true) }
        case "fullscreen":
            log("FULLSCREEN window=\(frontWindow?.windowNumber ?? -1)")
            frontWindow?.toggleFullScreen(nil)
        case "toolbar":
            let window = frontWindow
            log("TOOLBAR \(window?.toolbar?.items.map(\.itemIdentifier.rawValue) ?? []) fullscreen=\(window?.styleMask.contains(.fullScreen) == true) frame=\(window?.frame ?? .zero)")
        case "waitfor":
            let waited = await wait(seconds: 30) { holds(rest, model: model) }
            log("WAITFOR \(rest) \(waited.map { "ok after \($0) ms" } ?? "TIMED OUT")")
        case "state":
            log(state(model))
        case "minimise":
            log("MINIMISE can=\(pane?.canMinimise == true)")
            pane?.minimise()
        case "rename":
            // (The chip's menu is SwiftUI's own, which the driver's right click doesn't open.)
            pane?.jobs.first?.isRenaming = true
        case "restore":
            let job = pane?.jobs.first
            log("RESTORE can=\(job.map { pane?.canRestore($0) == true } ?? false)")
            if let job { pane?.restore(job) }
        case "tabs":
            await openTabs(Int(rest) ?? 1, model: model)
        case "host":
            guard let state = front(model), SSH.isValidDestination(rest) else { log("HOST \(rest) NOT OPENED"); break }
            state.newTab(on: model.host(HostModel.id(of: rest)) ?? HostModel(name: rest))
        case "quick":
            model.quick?.toggle()
        case "settings":
            // ⌘, through the menu, as a person would; then the pane's button in the window's toolbar.
            NSApp.activate()
            key("cmd+,")
            let found = await wait(seconds: 5) { click(rest) }
            log("SETTINGS \(rest) \(found == nil ? "NOT FOUND" : "ok")")
        case "startupfile":
            front(model)?.showStartupFile()
        case "addhost":
            front(model)?.present(.addHost)
        case "install":
            await install(rest)
        case "sidebar":
            NSApp.sendAction(#selector(NSSplitViewController.toggleSidebar(_:)), to: nil, from: nil)
        case "menubar":
            menuBarItem(choosing: rest.isEmpty ? nil : rest)
        case "login":
            guard let choice = LoginChoice.allCases.first(where: { "\($0)" == rest }) else { log("LOGIN \(rest) UNKNOWN"); break }
            model.loginItem.choose(choice, settings: model.settings)
            log("LOGIN \(rest) status=\(model.loginItem.status.rawValue) choice=\(model.loginItem.choice(settings: model.settings)) problem=\(model.loginItem.problem ?? "-")")
        case "closewindows":
            for window in NSApp.windows where window.isVisible && !(window is NSPanel) { window.performClose(nil) }
        default:
            log("UNKNOWN STEP \(step)")
        }
    }

    /// Click the menu bar item, write its menu's items and choose one. While a menu is open
    /// the main actor waits (menu tracking runs the main run loop in a mode of its own), so
    /// that is done from a timer on the run loop's common modes, which tracking includes.
    private static func menuBarItem(choosing title: String?) {
        func button(in view: NSView) -> NSStatusBarButton? {
            (view as? NSStatusBarButton) ?? view.subviews.lazy.compactMap { button(in: $0) }.first
        }
        guard let item = NSApp.windows.lazy.compactMap({ $0.contentView.flatMap(button(in:)) }).first else {
            log("MENUBAR NOT FOUND")
            return
        }
        log("MENUBAR icon \(item.image.map { "\(Int($0.size.width))x\(Int($0.size.height)) template=\($0.isTemplate)" } ?? "none")")
        menuChoice = title
        var observer: NSObjectProtocol?
        observer = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { note in
            if let observer { NotificationCenter.default.removeObserver(observer) }
            // (Posted on the main queue, as asked: the menu is the main actor's.)
            nonisolated(unsafe) let menu = note.object as? NSMenu
            MainActor.assumeIsolated { openMenu = menu }
            // SwiftUI fills the menu in as it opens: look once it is up.
            let timer = Timer(timeInterval: 0.3, repeats: false) { _ in MainActor.assumeIsolated { chooseInOpenMenu() } }
            RunLoop.main.add(timer, forMode: .common)
        }
        // The click returns once the menu has closed: it is made after this step.
        DispatchQueue.main.async { item.performClick(nil) }
    }

    private static var openMenu: NSMenu?
    private static var menuChoice: String?

    private static func chooseInOpenMenu() {
        guard let menu = openMenu else { return }
        openMenu = nil
        defer { menu.cancelTracking() }
        log("MENUBAR [\(menu.items.map { $0.isSeparatorItem ? "-" : $0.title + ($0.isEnabled ? "" : " (off)") }.joined(separator: ", "))]")
        guard let title = menuChoice else { return }
        guard let index = menu.items.firstIndex(where: { $0.title == title && $0.isEnabled }) else {
            log("MENUBAR \(title) NOT FOUND")
            return
        }
        // As a click does: the item's action is sent once the menu has closed.
        nonisolated(unsafe) let closing = menu
        var observer: NSObjectProtocol?
        observer = NotificationCenter.default.addObserver(forName: NSMenu.didEndTrackingNotification, object: menu, queue: .main) { _ in
            if let observer { NotificationCenter.default.removeObserver(observer) }
            DispatchQueue.main.async { closing.performActionForItem(at: index) }
        }
    }

    private static let logFile: FileHandle = {
        guard let path = ProcessInfo.processInfo.environment["SWIFTTY_DEBUG_LOG"] else { return .standardError }
        FileManager.default.createFile(atPath: path, contents: nil)
        return FileHandle(forWritingAtPath: path) ?? .standardError
    }()

    private static func log(_ text: String) {
        logFile.write(Data((text + "\n").utf8))
    }

    // MARK: Steps through the model

    /// Look again every 50 ms until the condition holds. Returns how long that took, in
    /// milliseconds; nil when it didn't within the time.
    private static func wait(seconds: Double, until condition: () -> Bool) async -> Int? {
        let started = ContinuousClock.now
        while !condition() {
            if ContinuousClock.now - started > .seconds(seconds) { return nil }
            try? await Task.sleep(for: .milliseconds(50))
        }
        let took = (ContinuousClock.now - started).components
        return Int(took.seconds) * 1000 + Int(took.attoseconds / 1_000_000_000_000_000)
    }

    private static func holds(_ condition: String, model: AppModel) -> Bool {
        let state = front(model)
        let pane = state?.selectedTab?.pane
        let word = condition.prefix { $0 != " " }
        let rest = String(condition.dropFirst(word.count).drop { $0 == " " })
        switch word {
        case "live": return pane?.status == .live
        case "prompt": return takesALine(pane)
        case "running": return pane?.shellState == .running
        case "offer": if case .offer = pane?.status { return true } else { return false }
        case "sheet": return state?.sheet != nil
        case "nosheet": return state != nil && state?.sheet == nil
        case "picker": return state?.pickingHost == true
        case "nopicker": return state?.pickingHost == false
        case "quick": return model.quick?.isVisible == true
        case "noquick": return model.quick?.isVisible == false
        case "plugins": return PluginCatalog.shared.state == .loaded
        case "tabs": return state?.tabs.count == Int(rest)
        case "selected": return state.flatMap { state in state.selectedTab.flatMap { state.tabs.firstIndex(of: $0) } } == Int(rest).map { $0 - 1 }
        case "windows": return model.windows.count == Int(rest)
        case "button": return elements().contains { $0.accessibilityRole().map(pressable.contains) == true && title($0) == rest }
        default: return false
        }
    }

    /// A `run` would be taken now. This is what PaneModel.submit asks for: the backend up,
    /// the tab at its prompt, and no file or file browser open over it. (A tab needn't have
    /// been shown for that: it has a terminal size from the start.)
    private static func takesALine(_ pane: PaneModel?) -> Bool {
        guard let pane else { return false }
        return pane.status == .live && pane.shellState == .prompt && pane.session == nil && pane.browser == nil
    }

    /// Type a text into the prompt and write the completion list that comes up for it.
    private static func complete(_ text: String, in pane: PaneModel?) async {
        guard let prompt = pane?.prompt else { log("COMPLETE \(text.debugDescription) no tab"); return }
        prompt.setText("")
        for character in text {
            typeCharacter(String(character))
            try? await Task.sleep(for: .milliseconds(10))
        }
        // The list is asked for as the text is typed, and comes a moment later.
        try? await Task.sleep(for: .milliseconds(400))
        let names = prompt.items.prefix(8).map { $0.display + ($0.detail.map { " (\($0))" } ?? "") }.joined(separator: ", ")
        log("COMPLETE \(text.debugDescription) showing=\(prompt.isShowingCompletions) sel=\(prompt.selection.map(String.init) ?? "nil") items=[\(names)]")
    }

    private static func state(_ model: AppModel) -> String {
        var line = "STATE windows=\(model.windows.count) quick=\(model.quick?.isVisible == true)"
            + " dock=\(NSApp.activationPolicy() == .regular) login=\(model.launch?.atLogin == true)"
        if let state = front(model) {
            let selected = state.selectedTab.flatMap { state.tabs.firstIndex(of: $0) }.map { String($0 + 1) } ?? "-"
            line += " front=\(state.isQuickTerminal ? "quick" : "window") active=\(model.activeWindowState === state)"
                + " tabs=\(state.tabs.count) selected=\(selected) busy=\(state.tabs.filter(\.isBusy).count)"
                + " shelf=[\((state.selectedTab?.pane.jobs ?? []).map { "\($0.command.debugDescription) \($0.exitCode.map { "ended \($0)" } ?? "running") name=\($0.name.debugDescription)" }.joined(separator: ", "))]"
                + " forwards=[\((state.selectedTab?.pane.forwards ?? []).map { "\($0.target)->\($0.localPort.map(String.init) ?? "-") open=\($0.connections)" }.joined(separator: ", "))]"
                + " question=\(state.selectedTab?.pane.linkQuestion?.target ?? "-")"
                + " picking=\(state.pickingHost) closing=\(state.closing != nil) sheet=\(state.sheet?.id ?? "-")"
        }
        return line
    }

    private static func openTabs(_ count: Int, model: AppModel) async {
        guard let state = front(model), let host = state.selectedTab?.host else { log("TABS no window"); return }
        for number in 1...max(count, 1) {
            let tab = state.newTab(on: host)
            let waited = await wait(seconds: 30) { takesALine(tab.pane) }
            log("TABS \(number): \(waited.map { "ready after \($0) ms" } ?? "NOT READY") remote=\(tab.pane.isRemote) cwd=\(tab.pane.cwd)")
        }
    }

    private static func install(_ id: String) async {
        let catalog = PluginCatalog.shared
        if catalog.state == .idle { catalog.refresh() }
        guard await wait(seconds: 20, until: { catalog.state == .loaded }) != nil,
              let entry = catalog.entries.first(where: { $0.id == id }) else { log("INSTALL \(id) NOT IN THE REPOSITORY"); return }
        if !catalog.isInstalled(entry) { catalog.install(entry) }
        let done = await wait(seconds: 30) { catalog.isInstalled(entry) && !catalog.installing.contains(id) }
        log("INSTALL \(id) \(done == nil ? "FAILED: \(catalog.problems[id] ?? "timed out")" : "ok")")
    }

    // MARK: Keys

    // A `key` step is made the way the keyboard makes one: a key code and the modifiers
    // held, as a CGEvent, and the system works out the characters. An event put together
    // from characters (NSEvent.keyEvent) is good enough for typing text, but the menu bar
    // doesn't treat it as a key press: it isn't brought up to date first, and ⇧⌘T would
    // match ⌘T.

    /// The keys that have a name in a `key` step.
    nonisolated static let namedKeys: [String: CGKeyCode] = [
        "esc": CGKeyCode(kVK_Escape), "return": CGKeyCode(kVK_Return), "tab": CGKeyCode(kVK_Tab),
        "delete": CGKeyCode(kVK_Delete), "space": CGKeyCode(kVK_Space),
        "up": CGKeyCode(kVK_UpArrow), "down": CGKeyCode(kVK_DownArrow),
        "left": CGKeyCode(kVK_LeftArrow), "right": CGKeyCode(kVK_RightArrow),
    ]

    /// Where each character's key is on a US keyboard: for what the layout in use can't place
    /// (a digit on a layout that needs Shift for digits is still the key in that spot).
    nonisolated static let ansiKeys: [String: CGKeyCode] = [
        "a": 0x00, "s": 0x01, "d": 0x02, "f": 0x03, "h": 0x04, "g": 0x05, "z": 0x06, "x": 0x07, "c": 0x08, "v": 0x09,
        "b": 0x0B, "q": 0x0C, "w": 0x0D, "e": 0x0E, "r": 0x0F, "y": 0x10, "t": 0x11,
        "1": 0x12, "2": 0x13, "3": 0x14, "4": 0x15, "6": 0x16, "5": 0x17, "=": 0x18, "9": 0x19, "7": 0x1A, "-": 0x1B,
        "8": 0x1C, "0": 0x1D, "]": 0x1E, "o": 0x1F, "u": 0x20, "[": 0x21, "i": 0x22, "p": 0x23, "l": 0x25, "j": 0x26,
        "'": 0x27, "k": 0x28, ";": 0x29, "\\": 0x2A, ",": 0x2B, "/": 0x2C, "n": 0x2D, "m": 0x2E, ".": 0x2F, "`": 0x32,
    ]

    /// The key that types each character on the keyboard layout in use.
    /// - Parameter command: with ⌘ held (some layouts give other letters then).
    private static func layoutKeys(command: Bool) -> [String: CGKeyCode] {
        var keys: [String: CGKeyCode] = [:]
        let source = TISCopyCurrentKeyboardLayoutInputSource().takeRetainedValue()
        guard let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return keys }
        let data = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue() as Data
        data.withUnsafeBytes { raw in
            guard let layout = raw.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return }
            // The lower codes are the main keys; the number pad's come after and don't replace them.
            for code in UInt16(0)..<128 {
                var dead: UInt32 = 0
                var characters = [UniChar](repeating: 0, count: 4)
                var length = 0
                let status = UCKeyTranslate(layout, code, UInt16(kUCKeyActionDown), command ? UInt32(cmdKey >> 8) : 0,
                                            UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysBit),
                                            &dead, characters.count, &length, &characters)
                guard status == noErr, length > 0 else { continue }
                let typed = String(utf16CodeUnits: characters, count: length)
                if keys[typed] == nil { keys[typed] = code }
            }
        }
        return keys
    }

    private static let plainLayoutKeys = layoutKeys(command: false)
    private static let commandLayoutKeys = layoutKeys(command: true)

    /// The key for a name in a `key` step: a named key, or the key that types that character.
    static func keyCode(for name: String, command: Bool) -> CGKeyCode? {
        namedKeys[name] ?? (command ? commandLayoutKeys[name] : nil) ?? plainLayoutKeys[name] ?? ansiKeys[name]
    }

    /// What a `key` step asks for, on the keyboard layout in use.
    static func keyStroke(_ spec: String) -> (code: CGKeyCode, flags: CGEventFlags)? {
        keyStroke(spec) { keyCode(for: $0, command: $1) }
    }

    /// What a `key` step asks for: "shift+cmd+t" is the T key with ⇧ and ⌘ held.
    /// - Parameter keyCode: finds the key for a name, given whether ⌘ is held.
    nonisolated static func keyStroke(_ spec: String, keyCode: (_ name: String, _ command: Bool) -> CGKeyCode?)
        -> (code: CGKeyCode, flags: CGEventFlags)? {
        var flags: CGEventFlags = []
        var parts = spec.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        // "cmd++" is ⌘ and the + key.
        var name = parts.popLast() ?? ""
        if name.isEmpty, parts.last?.isEmpty == true { parts.removeLast(); name = "+" }
        for part in parts {
            switch part.lowercased() {
            case "cmd": flags.insert(.maskCommand)
            case "alt", "opt": flags.insert(.maskAlternate)
            case "shift": flags.insert(.maskShift)
            case "ctrl": flags.insert(.maskControl)
            default: break
            }
        }
        // A capital letter is its key with Shift.
        if name.count == 1, name != name.lowercased() { flags.insert(.maskShift) }
        name = name.lowercased()
        guard let code = keyCode(name, flags.contains(.maskCommand)) else { return nil }
        // The arrow keys carry these two, as they do coming from the keyboard.
        if [kVK_UpArrow, kVK_DownArrow, kVK_LeftArrow, kVK_RightArrow].contains(Int(code)) {
            flags.formUnion([.maskNumericPad, .maskSecondaryFn])
        }
        return (code, flags)
    }

    /// A key going down and coming up, as events the app takes for the keyboard's own.
    nonisolated static func keyEvents(code: CGKeyCode, flags: CGEventFlags) -> [NSEvent] {
        [true, false].compactMap { down in
            guard let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else { return nil }
            event.flags = flags
            return NSEvent(cgEvent: event)
        }
    }

    /// Press the key a `key` step names. False when it names none.
    @discardableResult
    private static func key(_ spec: String) -> Bool {
        guard let stroke = keyStroke(spec) else { return false }
        for event in keyEvents(code: stroke.code, flags: stroke.flags) { NSApp.postEvent(event, atStart: false) }
        return true
    }

    /// Type one character of a `type` step into whatever has the keyboard. These are plain
    /// text, which a text view takes from the event's characters whatever key they name.
    private static func typeCharacter(_ characters: String) {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow else { return }
        let code: UInt16 = characters == "\r" ? 36 : characters == "s" ? 1 : characters == "f" ? 3 : 0
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [],
                                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                               context: nil, characters: characters, charactersIgnoringModifiers: characters,
                                               isARepeat: false, keyCode: code) else { continue }
            NSApp.postEvent(event, atStart: false)
        }
    }

    // MARK: What is on screen, through accessibility (asked from inside, no permission needed)

    private static func elements() -> [NSAccessibilityProtocol] {
        var out: [NSAccessibilityProtocol] = []
        func walk(_ element: Any, depth: Int) {
            guard depth < 60, out.count < 4000, let element = element as? NSAccessibilityProtocol else { return }
            out.append(element)
            for child in element.accessibilityChildren() ?? [] { walk(child, depth: depth + 1) }
        }
        for window in NSApp.windows where window.isVisible {
            walk(window, depth: 0)
            for sheet in window.sheets { walk(sheet, depth: 0) }
        }
        return out
    }

    private static func title(_ element: NSAccessibilityProtocol) -> String {
        for text in [element.accessibilityTitle(), element.accessibilityLabel(), element.accessibilityValue() as? String] {
            if let text, !text.isEmpty { return text }
        }
        return ""
    }

    private static let pressable: Set<NSAccessibility.Role> = [.button, .radioButton, .checkBox, .menuItem, .popUpButton]

    private static func click(_ wanted: String) -> Bool {
        for element in elements() {
            guard let role = element.accessibilityRole(), pressable.contains(role), title(element) == wanted else { continue }
            if let button = (element as? NSButton) ?? ((element as? NSCell)?.controlView as? NSButton) {
                button.performClick(nil)
                return true
            }
            if element.accessibilityPerformPress() { return true }
        }
        return false
    }

    /// Real clicks, one after the other, at a point counted from the window's top left corner.
    private static func click(x: Double, y: Double, count: Int = 1, right: Bool = false) {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow else { return }
        let point = NSPoint(x: x, y: Double(window.frame.height) - y)
        for number in 1...max(count, 1) {
            for type in right ? [NSEvent.EventType.rightMouseDown, .rightMouseUp] : [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                     windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: number, pressure: 1) else { continue }
                NSApp.postEvent(event, atStart: false)
            }
        }
    }

    /// Press at one point of the front window, move to another in steps, and let go (points
    /// counted from the window's top left corner).
    private static func drag(from: NSPoint, to: NSPoint) async {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow else { return }
        func post(_ type: NSEvent.EventType, _ point: NSPoint) {
            let location = NSPoint(x: point.x, y: Double(window.frame.height) - point.y)
            if let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                              windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                NSApp.postEvent(event, atStart: false)
            }
        }
        post(.leftMouseDown, from)
        try? await Task.sleep(for: .milliseconds(120))
        let steps = 12
        for step in 1...steps {
            let t = Double(step) / Double(steps)
            post(.leftMouseDragged, NSPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t))
            try? await Task.sleep(for: .milliseconds(40))
        }
        post(.leftMouseUp, to)
    }

    /// Turn the scroll wheel over a point of the front window (counted from its top left
    /// corner): that many lines up (positive) or down.
    private static func scroll(x: Double, y: Double, lines: Int32) {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow,
              let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: lines, wheel2: 0, wheel3: 0) else { return }
        // (Quartz counts from the top left of the main screen.)
        let top = (NSScreen.screens.first?.frame.maxY ?? 0) - window.frame.maxY
        wheel.location = CGPoint(x: window.frame.minX + x, y: top + y)
        guard let event = NSEvent(cgEvent: wheel) else { return }
        // The event is the window's own: it goes to the view under that point.
        if let view = window.contentView?.hitTest(window.contentView?.convert(NSPoint(x: x, y: window.frame.height - y), from: nil) ?? .zero) {
            view.scrollWheel(with: event)
        }
    }

    private static func dump(pane: PaneModel?) {
        var lines: [String] = []
        // (The window the steps act on, also while another app has the keyboard.)
        if let window = NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first(where: { $0.isVisible && !($0 is NSPanel) }) {
            lines.append("  window \(Int(window.frame.width))x\(Int(window.frame.height)) first responder: \(window.firstResponder.map { String(describing: type(of: $0)) } ?? "-")")
            // Where that responder sits: the views it is in, innermost first.
            var inside: [String] = []
            var view = (window.firstResponder as? NSView)?.superview
            while let next = view, inside.count < 5 {
                inside.append(String(describing: type(of: next)))
                view = next.superview
            }
            lines.append("  key=\(window.isKeyWindow) active=\(NSApp.isActive) responder in: \(inside.joined(separator: " < "))")
        }
        if let pane {
            lines.append("  keys: \(pane.focusTarget) shell=\(pane.shellState) status=\(pane.status) mode=\(pane.displayMode) variables=\(pane.showingEnvironment) output=\(pane.viewing != nil) grid=\(pane.grid.columns)x\(pane.grid.rows) rows=\(pane.liveRows) caret=\(pane.prompt.selectedRange.location) undo=\(pane.prompt.undo.canUndo) promptviews=\(pane.prompt.storage.layoutManagers.count)")
            lines.append("  prompt: \(pane.promptText.debugDescription) blocks: \(pane.blocks.count) last: \(pane.blocks.last.map { "\($0.command) → \($0.note?.text ?? "exit \(String(describing: $0.exitCode))")\($0.duration.map { " in \(Int($0 * 1000)) ms" } ?? "")" } ?? "-")")
            if let s = pane.session {
                lines.append("  DOC \(s.document.shownPath) mode=\(s.mode) edited=\(s.isEdited) new=\(s.isNew) canSave=\(s.canSave) canSwitch=\(s.canSwitch) mustSave=\(s.mustSaveToLook) asking=\(s.askingToClose) local=\(s.local?.lastPathComponent ?? "-") fetched=\(s.fetched) failed=\(s.fetchFailed) problem=\(s.problem ?? "-") chars=\(s.text.count)")
            } else {
                lines.append("  DOC none")
            }
            if let b = pane.browser {
                lines.append("  BROWSER \(b.folder) items=\(b.items.count) first=\(b.items.prefix(3).map(\.name)) hidden=\(b.showsHidden) problem=\(b.problem ?? "-") cwd=\(pane.cwd)")
            } else {
                lines.append("  BROWSER none cwd=\(pane.cwd)")
            }
        }
        for element in elements() {
            guard let role = element.accessibilityRole() else { continue }
            let text = title(element).replacingOccurrences(of: "\n", with: "⏎")
            guard !text.isEmpty else { continue }
            switch role {
            case .button, .radioButton, .checkBox, .popUpButton:
                var state = element.isAccessibilityEnabled() ? "" : " (disabled)"
                if role == .radioButton, (element.accessibilityValue() as? NSNumber)?.boolValue == true { state += " (selected)" }
                lines.append("  [\(text)]\(state)")
            case .staticText, .textField, .textArea:
                lines.append("  \(role == .textArea ? "TEXT" : "text"): \(text.prefix(160))")
            default:
                break
            }
        }
        log("DUMP\n" + lines.joined(separator: "\n") + "\nEND DUMP")
    }
}
#endif
