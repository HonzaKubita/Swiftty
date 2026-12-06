import AppKit
import Carbon.HIToolbox
import Testing
@testable import Swiftty

/// Which combinations the hotkey recorder never takes.
@MainActor
@Suite struct HotkeyRecorderTests {
    private func press(_ characters: String, code: Int, _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                                      context: nil, characters: characters, charactersIgnoringModifiers: characters,
                                      isARepeat: false, keyCode: UInt16(code)))
    }

    @Test func closeAndQuitAreLeftToTheApp() throws {
        #expect(HotkeyRecorderButton.isLeftToTheApp(try press("w", code: kVK_ANSI_W, .command)))
        #expect(HotkeyRecorderButton.isLeftToTheApp(try press("q", code: kVK_ANSI_Q, .command)))
        // Caps Lock, or the layout giving a capital, changes nothing about that.
        #expect(HotkeyRecorderButton.isLeftToTheApp(try press("W", code: kVK_ANSI_W, [.command, .capsLock])))
    }

    @Test func everythingElseCanBeTheHotkey() throws {
        #expect(!HotkeyRecorderButton.isLeftToTheApp(try press("w", code: kVK_ANSI_W, [.command, .shift])))
        #expect(!HotkeyRecorderButton.isLeftToTheApp(try press("q", code: kVK_ANSI_Q, [.command, .option])))
        #expect(!HotkeyRecorderButton.isLeftToTheApp(try press("w", code: kVK_ANSI_W, .control)))
        #expect(!HotkeyRecorderButton.isLeftToTheApp(try press("k", code: kVK_ANSI_K, .command)))
        #expect(!HotkeyRecorderButton.isLeftToTheApp(try press("`", code: kVK_ANSI_Grave, .control)))
    }
}
