import AppKit
import Carbon.HIToolbox
import SwiftUI
import Testing
@testable import Swiftty

/// The menu commands' shortcuts, and what the person changes about them.
@MainActor
@Suite struct ShortcutTests {
    private func press(_ characters: String, code: Int, _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                                      context: nil, characters: characters, charactersIgnoringModifiers: characters,
                                      isARepeat: false, keyCode: UInt16(code)))
    }

    @Test func theCommandsComeWithShortcutsNoTwoOfWhichAreTheSame() {
        let standard = MenuCommand.allCases.compactMap(\.standard)
        #expect(Set(standard).count == standard.count)
        // None of them is one the system's items or editing have, and every one can be a menu's.
        #expect(standard.allSatisfy { ShortcutBindings.problem(with: $0) == nil && $0.keyboardShortcut != nil })
        // Every command is in one group of the Settings pane.
        #expect(MenuCommand.groups.flatMap(\.commands).sorted { $0.rawValue < $1.rawValue }
                == MenuCommand.allCases.sorted { $0.rawValue < $1.rawValue })
    }

    @Test func aShortcutIsShownAsMenusShowIt() {
        #expect(Shortcut("t").display == "⌘T")
        #expect(Shortcut("d", [.command, .option, .shift]).display == "⌥⇧⌘D")
        #expect(Shortcut("left", [.command, .control]).display == "⌃⌘←")
        #expect(Shortcut("return").display == "⌘↩")
        #expect(Shortcut("]", [.command, .shift]).keyboardShortcut == KeyboardShortcut("]", modifiers: [.command, .shift]))
        #expect(Shortcut("up", [.command, .option]).keyboardShortcut == KeyboardShortcut(.upArrow, modifiers: [.command, .option]))
        #expect(Shortcut("nonsense").keyboardShortcut == nil)
        // The tabs are gone through with ⌃Tab, and back with ⇧ added.
        #expect(MenuCommand.nextTab.standard?.display == "⌃⇥" && MenuCommand.previousTab.standard?.display == "⌃⇧⇥")
        #expect(MenuCommand.previousTab.standard?.keyboardShortcut == KeyboardShortcut(.tab, modifiers: [.control, .shift]))
    }

    @Test func aKeyPressIsReadAsItsKeyAndModifiers() throws {
        #expect(Shortcut(event: try press("j", code: kVK_ANSI_J, [.command, .shift])) == Shortcut("j", [.command, .shift]))
        // Caps Lock and the like are no part of it.
        #expect(Shortcut(event: try press("J", code: kVK_ANSI_J, [.command, .capsLock])) == Shortcut("j"))
        #expect(Shortcut(event: try press("\r", code: kVK_Return, [.command, .option])) == Shortcut("return", [.command, .option]))
        #expect(Shortcut(event: try press("\u{F702}", code: kVK_LeftArrow, .control)) == Shortcut("left", .control))
        // ⇧Tab types a back tab; it is the Tab key all the same.
        #expect(Shortcut(event: try press("\u{19}", code: kVK_Tab, [.control, .shift])) == Shortcut("tab", [.control, .shift]))
        // A function key is none of the keys a menu shortcut can have here.
        #expect(Shortcut(event: try press("\u{F704}", code: kVK_F1, .command)) == nil)
    }

    @Test func aShortcutThatIsSomethingElsesIsRefused() {
        #expect(ShortcutBindings.problem(with: Shortcut("q")) != nil)
        #expect(ShortcutBindings.problem(with: Shortcut("c")) != nil)
        #expect(ShortcutBindings.problem(with: Shortcut("3")) != nil)
        #expect(ShortcutBindings.problem(with: Shortcut("j", .option)) != nil)
        #expect(ShortcutBindings.problem(with: Shortcut("j", [])) != nil)
        #expect(ShortcutBindings.problem(with: Shortcut("j", .control)) == nil)
        #expect(ShortcutBindings.problem(with: Shortcut("j", [.command, .shift])) == nil)
    }

    @Test func changingAShortcutTakesItFromTheCommandThatHadIt() {
        var bindings = ShortcutBindings()
        #expect(bindings.shortcut(for: .newTab) == Shortcut("t") && !bindings.isChanged)

        // A free combination: nobody loses anything.
        #expect(bindings.set(Shortcut("j"), for: .clear) == nil)
        #expect(bindings.shortcut(for: .clear) == Shortcut("j") && bindings.isChanged(.clear))
        #expect(bindings.command(with: Shortcut("k")) == nil)

        // Another command's: that command has none now.
        #expect(bindings.set(Shortcut("t"), for: .splitRight) == .newTab)
        #expect(bindings.shortcut(for: .newTab) == nil && bindings.isChanged(.newTab))
        #expect(bindings.shortcut(for: .splitRight) == Shortcut("t"))

        // None at all, and its own again.
        bindings.set(nil, for: .kill)
        #expect(bindings.shortcut(for: .kill) == nil)
        #expect(bindings.set(Shortcut("t"), for: .splitRight) == nil)
        // Resetting New Tab takes ⌘T back from the command it went to.
        #expect(bindings.reset(.newTab) == .splitRight)
        #expect(bindings.shortcut(for: .newTab) == Shortcut("t") && !bindings.isChanged(.newTab))
        #expect(bindings.shortcut(for: .splitRight) == nil)

        bindings.resetAll()
        #expect(bindings == ShortcutBindings())
    }

    @Test func theSettingsKeepTheChanges() {
        let storage = MemorySettings()
        let settings = AppSettings(storage: storage)
        #expect(settings.shortcuts == ShortcutBindings())
        settings.shortcuts.set(Shortcut("j", [.command, .shift]), for: .clear)
        settings.shortcuts.set(Shortcut("t"), for: .splitRight)
        settings.shortcuts.set(nil, for: .kill)

        let again = AppSettings(storage: storage).shortcuts
        #expect(again == settings.shortcuts)
        #expect(again.shortcut(for: .clear) == Shortcut("j", [.command, .shift]))
        #expect(again.shortcut(for: .newTab) == nil && again.shortcut(for: .kill) == nil)
        #expect(settings.hint(.clear) == " (⇧⌘J)" && settings.hint(.kill) == "")

        settings.shortcuts.resetAll()
        #expect(AppSettings(storage: storage).shortcuts == ShortcutBindings())
    }

    @Test func savedChangesThatCantHoldAreLeftOut() throws {
        // By hand, or by a version with other commands: a command that is gone, a shortcut
        // that is Quit's, and one given to two commands.
        let saved = try JSONEncoder().encode([
            "teleport": ShortcutBindings.Change.shortcut(Shortcut("j")),
            "clear": .shortcut(Shortcut("q")),
            "newTab": .shortcut(Shortcut("y")),
            "newWindow": .shortcut(Shortcut("y")),
            "splitRight": .shortcut(Shortcut("k")),
        ])
        let bindings = ShortcutBindings(saved: saved)
        // ⌘K went to Split Right, so Clear (whose ⌘Q was refused) has none.
        #expect(bindings.shortcut(for: .splitRight) == Shortcut("k"))
        #expect(bindings.shortcut(for: .clear) == nil)
        #expect(bindings.command(with: Shortcut("y")) != nil)
        let all = MenuCommand.allCases.compactMap { bindings.shortcut(for: $0) }
        #expect(Set(all).count == all.count)
        #expect(ShortcutBindings(saved: Data("not json".utf8)) == ShortcutBindings())
    }
}
