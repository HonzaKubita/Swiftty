import AppKit
import Carbon.HIToolbox
import SwiftUI

/// A key with modifiers that chooses a menu command.
struct Shortcut: Codable, Hashable, Sendable {
    /// The key: the character it types without modifiers (in lower case), or the name of a
    /// key that types none ("return", "left", …; see `named`).
    var key: String
    /// `NSEvent.ModifierFlags`, of which only ⌘ ⌥ ⌃ ⇧ are kept.
    var modifiers: UInt

    static let modifierMask: NSEvent.ModifierFlags = [.command, .option, .control, .shift]

    /// The keys that type no character of their own: how they are shown, what SwiftUI calls
    /// them, and their hardware code.
    static let named: [(name: String, symbol: String, key: KeyEquivalent, code: Int)] = [
        ("return", "↩", .return, kVK_Return), ("tab", "⇥", .tab, kVK_Tab), ("space", "Space", .space, kVK_Space),
        ("delete", "⌫", .delete, kVK_Delete), ("escape", "⎋", .escape, kVK_Escape),
        ("left", "←", .leftArrow, kVK_LeftArrow), ("right", "→", .rightArrow, kVK_RightArrow),
        ("up", "↑", .upArrow, kVK_UpArrow), ("down", "↓", .downArrow, kVK_DownArrow),
    ]

    init(_ key: String, _ modifiers: NSEvent.ModifierFlags = .command) {
        self.key = key
        self.modifiers = modifiers.intersection(Self.modifierMask).rawValue
    }

    /// The combination a key press is: the key as the layout has it without modifiers, so
    /// that ⇧⌘] is "]" with ⇧ (and not "}").
    init?(event: NSEvent) {
        let flags = event.modifierFlags.intersection(Self.modifierMask)
        if let named = Self.named.first(where: { $0.code == Int(event.keyCode) }) {
            self.init(named.name, flags)
        } else if let typed = event.characters(byApplyingModifiers: [])?.lowercased(), typed.count == 1,
                  typed.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value != 0x7F && !(0xF700...0xF8FF).contains($0.value) }) {
            self.init(typed, flags)
        } else {
            return nil
        }
    }

    var flags: NSEvent.ModifierFlags { NSEvent.ModifierFlags(rawValue: modifiers) }

    /// As menus write it: ⌃⌥⇧⌘ and the key.
    var display: String {
        var text = ""
        if flags.contains(.control) { text += "⌃" }
        if flags.contains(.option) { text += "⌥" }
        if flags.contains(.shift) { text += "⇧" }
        if flags.contains(.command) { text += "⌘" }
        return text + (Self.named.first { $0.name == key }?.symbol ?? key.uppercased())
    }

    /// The shortcut for a SwiftUI menu item. Nil for a key that is none (a saved one that
    /// can't be read as a key any more).
    var keyboardShortcut: KeyboardShortcut? {
        var eventModifiers: SwiftUI.EventModifiers = []
        if flags.contains(.command) { eventModifiers.insert(.command) }
        if flags.contains(.option) { eventModifiers.insert(.option) }
        if flags.contains(.control) { eventModifiers.insert(.control) }
        if flags.contains(.shift) { eventModifiers.insert(.shift) }
        if let named = Self.named.first(where: { $0.name == key }) { return KeyboardShortcut(named.key, modifiers: eventModifiers) }
        guard key.count == 1, let character = key.first else { return nil }
        return KeyboardShortcut(KeyEquivalent(character), modifiers: eventModifiers)
    }
}

/// The menu commands whose shortcut the person can choose (Settings › Shortcuts).
enum MenuCommand: String, CaseIterable, Identifiable, Sendable {
    case newWindow, newTab, newTabOn, quickTerminal, close, closeWindow
    case runInShell, showVariables, browseFiles, startupFile, showLastOutput, findInLastOutput, minimise, stop, kill, clear
    case nextTab, previousTab, renameTab, tabIcon
    case splitRight, splitDown, splitLeft, splitUp
    case paneLeft, paneRight, paneUp, paneDown
    case dividerLeft, dividerRight, dividerUp, dividerDown

    var id: String { rawValue }

    /// The menus, in the menu bar's order, with their commands in theirs.
    static let groups: [(title: String, commands: [MenuCommand])] = [
        ("File", [.newWindow, .newTab, .newTabOn, .quickTerminal, .close, .closeWindow]),
        ("Shell", [.runInShell, .showVariables, .browseFiles, .startupFile, .showLastOutput, .findInLastOutput, .minimise, .stop, .kill, .clear]),
        ("Tabs", [.nextTab, .previousTab, .renameTab, .tabIcon]),
        ("Panes", [.splitRight, .splitDown, .splitLeft, .splitUp, .paneLeft, .paneRight, .paneUp, .paneDown,
                   .dividerLeft, .dividerRight, .dividerUp, .dividerDown]),
    ]

    var title: String {
        switch self {
        case .newWindow: "New Window"
        case .newTab: "New Tab"
        case .newTabOn: "New Tab on…"
        case .quickTerminal: "Show Quick Terminal (in the menu)"
        case .close: "Close Tab or Pane"
        case .closeWindow: "Close Window"
        case .runInShell: "Run in Your Shell"
        case .showVariables: "Show Variables"
        case .browseFiles: "Browse Files"
        case .startupFile: "Startup File…"
        case .showLastOutput: "Show All of the Last Output"
        case .findInLastOutput: "Find in the Last Output…"
        case .minimise: "Minimise Program"
        case .stop: "Stop Program"
        case .kill: "Kill Program"
        case .clear: "Clear"
        case .nextTab: "Show Next Tab"
        case .previousTab: "Show Previous Tab"
        case .renameTab: "Rename Tab…"
        case .tabIcon: "Choose Tab Icon…"
        case .splitRight: "Split Right"
        case .splitDown: "Split Down"
        case .splitLeft: "Split Left"
        case .splitUp: "Split Up"
        case .paneLeft: "Select the Pane on the Left"
        case .paneRight: "Select the Pane on the Right"
        case .paneUp: "Select the Pane Above"
        case .paneDown: "Select the Pane Below"
        case .dividerLeft: "Move the Divider Left"
        case .dividerRight: "Move the Divider Right"
        case .dividerUp: "Move the Divider Up"
        case .dividerDown: "Move the Divider Down"
        }
    }

    /// The shortcut the command comes with; nil for one that comes with none.
    var standard: Shortcut? {
        switch self {
        case .newWindow: Shortcut("n")
        case .newTab: Shortcut("t")
        case .newTabOn: Shortcut("t", [.command, .shift])
        case .quickTerminal, .startupFile: nil
        case .close: Shortcut("w")
        case .closeWindow: Shortcut("w", [.command, .shift])
        case .runInShell: Shortcut("return")
        case .showVariables: Shortcut("e", [.command, .shift])
        case .browseFiles: Shortcut("b")
        case .showLastOutput: Shortcut("o", [.command, .shift])
        case .findInLastOutput: Shortcut("f", [.command, .shift])
        case .minimise: Shortcut("m", [.command, .shift])
        case .stop: Shortcut(".")
        case .kill: Shortcut(".", [.command, .option])
        case .clear: Shortcut("k")
        case .nextTab: Shortcut("tab", .control)
        case .previousTab: Shortcut("tab", [.control, .shift])
        case .renameTab: Shortcut("r", [.command, .shift])
        case .tabIcon: Shortcut("i", [.command, .shift])
        case .splitRight: Shortcut("d")
        case .splitDown: Shortcut("d", [.command, .shift])
        case .splitLeft: Shortcut("d", [.command, .option])
        case .splitUp: Shortcut("d", [.command, .option, .shift])
        case .paneLeft: Shortcut("left", [.command, .option])
        case .paneRight: Shortcut("right", [.command, .option])
        case .paneUp: Shortcut("up", [.command, .option])
        case .paneDown: Shortcut("down", [.command, .option])
        case .dividerLeft: Shortcut("left", [.command, .control])
        case .dividerRight: Shortcut("right", [.command, .control])
        case .dividerUp: Shortcut("up", [.command, .control])
        case .dividerDown: Shortcut("down", [.command, .control])
        }
    }
}

/// Which shortcut each menu command has: the ones it comes with, and what the person
/// changed about them. No two commands have the same one.
struct ShortcutBindings: Equatable, Sendable {
    /// What was changed, by the command's name: another shortcut, or none at all (`cleared`).
    private(set) var changes: [String: Change] = [:]

    enum Change: Codable, Equatable, Sendable {
        case shortcut(Shortcut)
        case cleared
    }

    /// The combinations that belong to something whose shortcut can't be chosen here: the
    /// system's own menu items, editing, and the tabs by number.
    static let taken: [Shortcut: String] = {
        var taken: [Shortcut: String] = [
            Shortcut("q"): "Quit Swiftty", Shortcut("h"): "Hide Swiftty", Shortcut("h", [.command, .option]): "Hide Others",
            Shortcut(","): "Settings…", Shortcut("m"): "Minimize", Shortcut("f", [.command, .control]): "Enter Full Screen",
            Shortcut("x"): "Cut", Shortcut("c"): "Copy", Shortcut("v"): "Paste", Shortcut("a"): "Select All",
            Shortcut("z"): "Undo", Shortcut("z", [.command, .shift]): "Redo", Shortcut("s"): "Save, in the editor",
        ]
        for number in 1...9 { taken[Shortcut("\(number)")] = "Tab \(number)" }
        return taken
    }()

    init() {}

    func shortcut(for command: MenuCommand) -> Shortcut? {
        switch changes[command.rawValue] {
        case .shortcut(let shortcut): shortcut
        case .cleared: nil
        case nil: command.standard
        }
    }

    func isChanged(_ command: MenuCommand) -> Bool { changes[command.rawValue] != nil }
    var isChanged: Bool { !changes.isEmpty }

    /// The command that has this shortcut now.
    func command(with shortcut: Shortcut) -> MenuCommand? {
        MenuCommand.allCases.first { self.shortcut(for: $0) == shortcut }
    }

    /// Why a shortcut can't be a menu command's; nil when it can.
    static func problem(with shortcut: Shortcut) -> String? {
        if let owner = taken[shortcut] { return "\(shortcut.display) is “\(owner)”." }
        // Without ⌘ or ⌃ the key is one that types, or one the command line has a use for.
        if shortcut.flags.isDisjoint(with: [.command, .control]) { return "A shortcut needs ⌘ or ⌃ in it." }
        return nil
    }

    /// Give a command a shortcut, or none.
    /// - Returns: the command that had the shortcut until now, and has none any more.
    @discardableResult
    mutating func set(_ shortcut: Shortcut?, for command: MenuCommand) -> MenuCommand? {
        let loser = shortcut.flatMap(self.command(with:)).flatMap { $0 == command ? nil : $0 }
        if let loser { record(nil, for: loser) }
        record(shortcut, for: command)
        return loser
    }

    /// Give a command back the shortcut it comes with.
    /// - Returns: the command that had taken that shortcut meanwhile, and has none any more.
    @discardableResult
    mutating func reset(_ command: MenuCommand) -> MenuCommand? {
        set(command.standard, for: command)
    }

    mutating func resetAll() { changes = [:] }

    /// (Only what differs from the shortcut a command comes with is kept.)
    private mutating func record(_ shortcut: Shortcut?, for command: MenuCommand) {
        if shortcut == command.standard {
            changes[command.rawValue] = nil
        } else {
            changes[command.rawValue] = shortcut.map(Change.shortcut) ?? .cleared
        }
    }

    // MARK: As the preferences keep them

    /// The changes as data; nil when they can't be written.
    var saved: Data? { try? JSONEncoder().encode(changes) }

    /// The bindings a saved value stands for. Changes for commands this version doesn't
    /// have, and shortcuts it wouldn't take, are left out: those commands keep their own.
    init(saved: Data?) {
        guard let saved, let read = try? JSONDecoder().decode([String: Change].self, from: saved) else { return }
        var given = Set<Shortcut>()
        for command in MenuCommand.allCases {
            switch read[command.rawValue] {
            case .shortcut(let shortcut):
                // (Of two commands that were given the same one, the first has it.)
                if Self.problem(with: shortcut) == nil, shortcut.keyboardShortcut != nil, given.insert(shortcut).inserted {
                    record(shortcut, for: command)
                }
            case .cleared:
                record(nil, for: command)
            case nil:
                break
            }
        }
        // A command whose own shortcut another one was given has none.
        for command in MenuCommand.allCases where changes[command.rawValue] == nil {
            if let standard = command.standard, given.contains(standard) { record(nil, for: command) }
        }
    }
}

extension View {
    /// The shortcut the person has for a menu command (Settings › Shortcuts).
    func shortcut(_ command: MenuCommand, in settings: AppSettings) -> some View {
        keyboardShortcut(settings.shortcuts.shortcut(for: command)?.keyboardShortcut)
    }
}

extension AppSettings {
    /// A command's shortcut for a tooltip, in brackets after a space; nothing when it has none.
    func hint(_ command: MenuCommand) -> String {
        shortcuts.shortcut(for: command).map { " (\($0.display))" } ?? ""
    }
}
