import AppKit
import Carbon.HIToolbox
import Observation
import TerminalKit

/// A key combination for the global hotkey.
struct Hotkey: Codable, Equatable, Sendable {
    var keyCode: UInt32
    var modifiers: NSEvent.ModifierFlags.RawValue

    static let `default` = Hotkey(keyCode: UInt32(kVK_ANSI_Grave), modifiers: NSEvent.ModifierFlags.control.rawValue)

    var flags: NSEvent.ModifierFlags { NSEvent.ModifierFlags(rawValue: modifiers) }

    /// Carbon modifier mask for RegisterEventHotKey.
    var carbonModifiers: UInt32 {
        var m: UInt32 = 0
        if flags.contains(.command) { m |= UInt32(cmdKey) }
        if flags.contains(.option) { m |= UInt32(optionKey) }
        if flags.contains(.control) { m |= UInt32(controlKey) }
        if flags.contains(.shift) { m |= UInt32(shiftKey) }
        return m
    }

    var display: String {
        var s = ""
        if flags.contains(.control) { s += "⌃" }
        if flags.contains(.option) { s += "⌥" }
        if flags.contains(.shift) { s += "⇧" }
        if flags.contains(.command) { s += "⌘" }
        return s + Self.keyName(keyCode)
    }

    static func keyName(_ code: UInt32) -> String {
        switch Int(code) {
        case kVK_Space: return "Space"
        case kVK_ANSI_Grave: return "`"
        case kVK_Return: return "↩"
        case kVK_Tab: return "⇥"
        case kVK_Escape: return "⎋"
        default:
            let source = TISCopyCurrentKeyboardLayoutInputSource().takeRetainedValue()
            guard let ptr = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return "#\(code)" }
            let data = Unmanaged<CFData>.fromOpaque(ptr).takeUnretainedValue() as Data
            var dead: UInt32 = 0
            var chars = [UniChar](repeating: 0, count: 4)
            var len = 0
            data.withUnsafeBytes { raw in
                let layout = raw.bindMemory(to: UCKeyboardLayout.self).baseAddress!
                UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                               OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, 4, &len, &chars)
            }
            return String(utf16CodeUnits: chars, count: len).uppercased()
        }
    }
}

/// Where preferences are kept: UserDefaults in the app, a dictionary in tests.
protocol SettingsStorage {
    func object(forKey key: String) -> Any?
    func set(_ value: Any?, forKey key: String)
}

extension UserDefaults: SettingsStorage {}

/// Swiftty's own list of hosts, as the preferences keep it: the names the ssh config
/// knows them by, in the order they were added.
///
/// (Versions up to 0.6.0 kept the hosts added by hand under "hosts", and listed every
/// ssh config entry beside them. That list is not read: this one starts empty.)
struct HostListStore {
    static let key = "hostList"
    /// Where a list that couldn't be read is put, so that saving a new list loses nothing.
    static let unreadableKey = "hostList.unreadable"

    let storage: any SettingsStorage

    struct Loaded: Equatable {
        var hosts: [String] = []
        /// Why the saved list couldn't be used, when there was one.
        var problem: String?
    }

    func load() -> Loaded {
        guard let stored = storage.object(forKey: Self.key) else { return Loaded() }
        guard let hosts = stored as? [String] else {
            // The list starts empty, and the next host added is saved over what is there:
            // keep what couldn't be read beside it.
            storage.set(stored, forKey: Self.unreadableKey)
            return Loaded(problem: "Your list of hosts couldn't be read. What was saved is kept in Swiftty's settings as “\(Self.unreadableKey)”.")
        }
        return Loaded(hosts: hosts)
    }

    func save(_ hosts: [String]) {
        storage.set(hosts, forKey: Self.key)
    }
}

/// Swiftty's preferences, saved in UserDefaults.
@MainActor
@Observable
final class AppSettings {
    static let shared = AppSettings()
    private let storage: any SettingsStorage

    var optionIsMeta: Bool { didSet { storage.set(optionIsMeta, forKey: "optionIsMeta"); TerminalEngine.optionComposes = !optionIsMeta } }
    /// Ask before closing a tab while a command runs in it, and before quitting with any.
    var confirmCloseBusy: Bool { didSet { storage.set(confirmCloseBusy, forKey: "confirmCloseBusy") } }
    /// The tabs are shown along the top of the window too (they are always in the sidebar).
    var showTabBar: Bool { didSet { storage.set(showTabBar, forKey: "showTabBar") } }
    var quickTerminalEnabled: Bool { didSet { storage.set(quickTerminalEnabled, forKey: "quickTerminalEnabled") } }
    var hotkey: Hotkey {
        didSet {
            if let data = try? JSONEncoder().encode(hotkey) { storage.set(data, forKey: "hotkey") }
        }
    }
    /// Hide the Dock icon while no normal window is open (Swiftty is in the menu bar then).
    var hideDockWithoutWindows: Bool { didSet { storage.set(hideDockWithoutWindows, forKey: "hideDockWithoutWindows") } }

    /// The icon Swiftty shows in the Dock while it runs.
    var dockIcon: DockIconStyle { didSet { storage.set(dockIcon.rawValue, forKey: "dockIcon") } }
    /// The icon of Swiftty's menu bar item.
    var menuBarIcon: MenuBarIconStyle { didSet { storage.set(menuBarIcon.rawValue, forKey: "menuBarIcon") } }

    /// What Swiftty shows when macOS starts it at login. (Whether it starts then is macOS's
    /// to say: see `LoginItem`.)
    var loginOpens: LoginOpens { didSet { storage.set(loginOpens.rawValue, forKey: "loginOpens") } }

    /// The welcome sheet was finished.
    var onboardingDone: Bool { didSet { storage.set(onboardingDone, forKey: "onboardingDone") } }

    /// The person has been shown the startup file (~/.swifttyrc) and how to bring their shell's setup over.
    var startupFileOffered: Bool { didSet { storage.set(startupFileOffered, forKey: "startupFileOffered") } }

    /// The version whose release notes the person has been shown (nil before the first launch is over).
    var notesSeenFor: String? { didSet { storage.set(notesSeenFor, forKey: "notesSeenFor") } }

    /// The menu commands' shortcuts, as the person changed them (Settings › Shortcuts).
    var shortcuts: ShortcutBindings { didSet { storage.set(shortcuts.saved, forKey: "shortcuts") } }

    /// Swiftty's own list of hosts: the ssh config names of the machines the menus offer.
    var hostList: [String] {
        didSet {
            HostListStore(storage: storage).save(hostList)
            // The list as it is now is saved: whatever was wrong with it before is over.
            hostListProblem = nil
        }
    }
    /// Why the saved host list couldn't be read, until a new one is saved, for Settings to show.
    private(set) var hostListProblem: String?

    /// - Parameter storage: where the preferences are kept (a dictionary in tests).
    init(storage: any SettingsStorage = UserDefaults.standard) {
        self.storage = storage
        func flag(_ key: String, unset: Bool) -> Bool { storage.object(forKey: key) as? Bool ?? unset }
        optionIsMeta = flag("optionIsMeta", unset: true)
        confirmCloseBusy = flag("confirmCloseBusy", unset: true)
        showTabBar = flag("showTabBar", unset: true)
        quickTerminalEnabled = flag("quickTerminalEnabled", unset: true)
        hideDockWithoutWindows = flag("hideDockWithoutWindows", unset: true)
        dockIcon = (storage.object(forKey: "dockIcon") as? String).flatMap(DockIconStyle.init(rawValue:)) ?? .classic
        menuBarIcon = (storage.object(forKey: "menuBarIcon") as? String).flatMap(MenuBarIconStyle.init(rawValue:)) ?? .chevron
        loginOpens = (storage.object(forKey: "loginOpens") as? String).flatMap(LoginOpens.init(rawValue:)) ?? .window
        let onboarded = flag("onboardingDone", unset: false)
        onboardingDone = onboarded
        startupFileOffered = flag("startupFileOffered", unset: false)
        // Someone who used Swiftty before it had release notes has seen none of them.
        notesSeenFor = storage.object(forKey: "notesSeenFor") as? String ?? (onboarded ? "" : nil)
        hotkey = (storage.object(forKey: "hotkey") as? Data).flatMap { try? JSONDecoder().decode(Hotkey.self, from: $0) } ?? .default
        shortcuts = ShortcutBindings(saved: storage.object(forKey: "shortcuts") as? Data)
        let saved = HostListStore(storage: storage).load()
        hostList = saved.hosts
        hostListProblem = saved.problem
        TerminalEngine.optionComposes = !optionIsMeta
    }
}
