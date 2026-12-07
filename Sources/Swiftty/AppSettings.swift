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

/// A host the person added by hand (the rest come from ~/.ssh/config).
struct SavedHost: Codable, Hashable {
    var name: String
    var destination: String
}

/// Where preferences are kept: UserDefaults in the app, a dictionary in tests.
protocol SettingsStorage {
    func object(forKey key: String) -> Any?
    func set(_ value: Any?, forKey key: String)
}

extension UserDefaults: SettingsStorage {}

/// The hosts added in Swiftty, as the preferences keep them.
struct SavedHostsStore {
    static let key = "hosts"
    /// Where a list that couldn't be read is put, so that saving a new list loses nothing.
    static let unreadableKey = "hosts.unreadable"

    let storage: any SettingsStorage

    struct Loaded: Equatable {
        var hosts: [SavedHost] = []
        /// Why the saved list couldn't be used, when there was one.
        var problem: String?
    }

    func load() -> Loaded {
        guard let stored = storage.object(forKey: Self.key) else { return Loaded() }
        do {
            guard let data = stored as? Data else { throw CocoaError(.coderInvalidValue) }
            return Loaded(hosts: try JSONDecoder().decode([SavedHost].self, from: data))
        } catch {
            // The list starts empty, and the next host added is saved over what is there:
            // keep what couldn't be read beside it.
            storage.set(stored, forKey: Self.unreadableKey)
            return Loaded(problem: "The hosts you added before couldn't be read. They are kept in Swiftty's settings as “\(Self.unreadableKey)”. (\(error.localizedDescription))")
        }
    }

    func save(_ hosts: [SavedHost]) throws {
        storage.set(try JSONEncoder().encode(hosts), forKey: Self.key)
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
    /// With the quick terminal on: hide the Dock icon when no normal window is open.
    var hideDockWithoutWindows: Bool { didSet { storage.set(hideDockWithoutWindows, forKey: "hideDockWithoutWindows") } }

    /// The welcome sheet was finished.
    var onboardingDone: Bool { didSet { storage.set(onboardingDone, forKey: "onboardingDone") } }

    /// The person has been shown the startup file (~/.swifttyrc) and how to bring their shell's setup over.
    var startupFileOffered: Bool { didSet { storage.set(startupFileOffered, forKey: "startupFileOffered") } }

    /// The version whose release notes the person has been shown (nil before the first launch is over).
    var notesSeenFor: String? { didSet { storage.set(notesSeenFor, forKey: "notesSeenFor") } }

    /// The hosts added in Swiftty (the rest come from ~/.ssh/config).
    var savedHosts: [SavedHost] {
        didSet {
            do {
                try SavedHostsStore(storage: storage).save(savedHosts)
                // The list as it is now is saved: whatever was wrong with it before is over.
                savedHostsProblem = nil
            } catch {
                savedHostsProblem = "The host list couldn't be saved. (\(error.localizedDescription))"
            }
        }
    }
    /// What is wrong with the saved list of added hosts right now (it couldn't be read, or
    /// the last change to it couldn't be saved), for Settings to show.
    private(set) var savedHostsProblem: String?

    /// - Parameter storage: where the preferences are kept (a dictionary in tests).
    init(storage: any SettingsStorage = UserDefaults.standard) {
        self.storage = storage
        func flag(_ key: String, unset: Bool) -> Bool { storage.object(forKey: key) as? Bool ?? unset }
        optionIsMeta = flag("optionIsMeta", unset: true)
        confirmCloseBusy = flag("confirmCloseBusy", unset: true)
        showTabBar = flag("showTabBar", unset: true)
        quickTerminalEnabled = flag("quickTerminalEnabled", unset: true)
        hideDockWithoutWindows = flag("hideDockWithoutWindows", unset: true)
        let onboarded = flag("onboardingDone", unset: false)
        onboardingDone = onboarded
        startupFileOffered = flag("startupFileOffered", unset: false)
        // Someone who used Swiftty before it had release notes has seen none of them.
        notesSeenFor = storage.object(forKey: "notesSeenFor") as? String ?? (onboarded ? "" : nil)
        hotkey = (storage.object(forKey: "hotkey") as? Data).flatMap { try? JSONDecoder().decode(Hotkey.self, from: $0) } ?? .default
        let saved = SavedHostsStore(storage: storage).load()
        savedHosts = saved.hosts
        savedHostsProblem = saved.problem
        TerminalEngine.optionComposes = !optionIsMeta
    }
}
