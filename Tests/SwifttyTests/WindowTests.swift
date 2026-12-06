import Foundation
import Testing
@testable import Swiftty

// None of these tests opens a tab: a tab starts a backend and a terminal view, which need
// the running app. What a tab's contents decide is tested through the pure functions that
// decide it (`WindowState.front`, `WindowState.closeStep`, `AppModel.quitWarning`).

/// What a window that just opened shows first, and what that settles.
@Suite struct WindowGreetingTests {
    private func decide(onboardingDone: Bool = true, isFirstWindow: Bool = true, unseenNotes: String? = nil,
                        startupFileOffered: Bool = true, startupFileMissing: Bool = false) -> WindowGreeting {
        .decide(onboardingDone: onboardingDone, isFirstWindow: isFirstWindow, unseenNotes: unseenNotes,
                startupFileOffered: startupFileOffered, startupFileMissing: startupFileMissing)
    }

    @Test func someoneNewIsWelcomedInTheFirstWindowOnly() {
        // The welcome settles nothing by showing: finishing it does.
        #expect(decide(onboardingDone: false, startupFileOffered: false, startupFileMissing: true) == WindowGreeting(sheet: .welcome))
        #expect(decide(onboardingDone: false, isFirstWindow: false, startupFileOffered: false, startupFileMissing: true) == WindowGreeting())
    }

    @Test func theWelcomeComesBeforeAnyReleaseNotes() {
        #expect(decide(onboardingDone: false, unseenNotes: "0.5.0").sheet == .welcome)
    }

    @Test func anUpdateShowsItsNotesOnceAndLeavesTheStartupFileForAfter() {
        let greeting = decide(unseenNotes: "0.5.0", startupFileOffered: false, startupFileMissing: true)
        #expect(greeting == WindowGreeting(sheet: .whatsNew(version: "0.5.0"), marksNotesSeen: true))
        // The offer isn't used up by the sheet that comes before it.
        #expect(!greeting.marksStartupFileOffered)
    }

    @Test func theStartupFileIsOfferedOnceToSomeoneWithoutOne() {
        #expect(decide(startupFileOffered: false, startupFileMissing: true)
            == WindowGreeting(sheet: .startupFile, marksNotesSeen: true, marksStartupFileOffered: true))
        // A startup file is there already: nothing to offer, now or later.
        #expect(decide(startupFileOffered: false, startupFileMissing: false)
            == WindowGreeting(sheet: nil, marksNotesSeen: true, marksStartupFileOffered: true))
        #expect(decide(startupFileOffered: true, startupFileMissing: true) == WindowGreeting(marksNotesSeen: true))
    }

    @Test func aWindowWithNothingToSayStillCountsTheNotesAsSeen() {
        #expect(decide() == WindowGreeting(marksNotesSeen: true))
        #expect(decide(isFirstWindow: false) == WindowGreeting(marksNotesSeen: true))
    }

    @Test func afterTheReleaseNotesTheStartupFileHasItsTurn() {
        #expect(WindowGreeting.afterWhatsNew(startupFileOffered: false, startupFileMissing: true)
            == WindowGreeting(sheet: .startupFile, marksStartupFileOffered: true))
        #expect(WindowGreeting.afterWhatsNew(startupFileOffered: false, startupFileMissing: false)
            == WindowGreeting(marksStartupFileOffered: true))
        #expect(WindowGreeting.afterWhatsNew(startupFileOffered: true, startupFileMissing: true) == WindowGreeting())
    }
}

@Suite struct WindowRequestTests {
    @Test func everyRequestIsItsOwn() {
        // Equal values would bring an open window forward instead of opening another.
        #expect(WindowRequest() != WindowRequest())
        #expect(WindowRequest(host: "ssh:devbox") != WindowRequest(host: "ssh:devbox"))
        #expect(WindowRequest(host: "ssh:devbox").host == "ssh:devbox")
    }
}

/// A window's sheets: one at a time, and one may wait behind another.
@MainActor
@Suite struct WindowSheetTests {
    private let app = AppModel(settings: AppSettings(storage: MemorySettings()))

    @Test func aWindowShowsTheSheetItIsAskedFor() {
        let state = WindowState(app: app)
        #expect(!state.isPresenting)
        state.present(.addHost)
        #expect(state.sheet?.id == "addHost")
        #expect(state.isPresenting)
    }

    @Test func theQuickTerminalShowsNoSheets() {
        let quick = WindowState(app: app, isQuickTerminal: true)
        quick.present(.addHost)
        #expect(quick.sheet == nil)
        quick.greet(with: .welcome)
        #expect(quick.sheet == nil)
    }

    @Test func theSheetThatWaitsComesUpWhenTheFirstIsDismissed() {
        let state = WindowState(app: app)
        var asked = 0
        state.greet(with: .whatsNew(version: "0.5.0")) {
            asked += 1
            return .addHost
        }
        #expect(state.sheet?.id == "whatsNew:0.5.0")
        #expect(asked == 0)

        // What the sheet's dismissal does: the binding goes to nil, then onDismiss runs.
        state.sheet = nil
        state.sheetDismissed()
        #expect(state.sheet?.id == "addHost")
        #expect(asked == 1)

        // It waited behind one sheet, not behind every sheet from then on.
        state.sheet = nil
        state.sheetDismissed()
        #expect(state.sheet == nil)
        #expect(asked == 1)
    }

    @Test func nothingFollowsWhenTheOneThatWaitedIsNoLongerDue() {
        let state = WindowState(app: app)
        state.greet(with: .whatsNew(version: "0.5.0")) { nil }
        state.sheet = nil
        state.sheetDismissed()
        #expect(state.sheet == nil)
    }

    @Test func theOneThatWaitsKeepsWaitingWhileAnotherSheetIsUp() {
        let state = WindowState(app: app)
        state.greet(with: .whatsNew(version: "0.5.0")) { .addHost }
        // Another sheet took the first one's place before its dismissal was reported.
        state.present(.welcome)
        state.sheetDismissed()
        #expect(state.sheet?.id == "welcome")
        state.sheet = nil
        state.sheetDismissed()
        #expect(state.sheet?.id == "addHost")
    }

    @Test func aWindowWithNothingToSayHasNothingWaitingEither() {
        let state = WindowState(app: app)
        state.greet(with: nil) { .addHost }
        #expect(state.sheet == nil)
        state.sheetDismissed()
        #expect(state.sheet == nil)
    }
}

/// Which window the menu's commands act on.
@MainActor
@Suite struct CommandTargetTests {
    private let app = AppModel(settings: AppSettings(storage: MemorySettings()))

    @Test func theWindowThatLastGotTheKeyboardIsTheActiveOne() {
        let first = WindowState(app: app), second = WindowState(app: app)
        #expect(app.activeWindowState == nil)
        #expect(app.commandTarget == nil)
        app.setActive(first, true)
        #expect(app.activeWindowState === first)
        #expect(app.commandTarget === first)
        app.setActive(second, true)
        #expect(app.commandTarget === second)
    }

    @Test func aWindowThatLostTheKeyboardOnlyStepsDownIfItHadIt() {
        let first = WindowState(app: app), second = WindowState(app: app)
        // Going from one window to the other, the new one may report before the old one.
        app.setActive(first, true)
        app.setActive(second, true)
        app.setActive(first, false)
        #expect(app.activeWindowState === second)
        app.setActive(second, false)
        #expect(app.activeWindowState == nil)
    }

    @Test func commandsWaitWhileASheetIsUpOverTheActiveWindow() {
        let state = WindowState(app: app)
        app.setActive(state, true)
        // The window still says it is active while its own sheet has the keyboard.
        state.present(.welcome)
        #expect(app.activeWindowState === state)
        #expect(app.commandTarget == nil)
        state.sheet = nil
        #expect(app.commandTarget === state)
    }

    @Test func whatCommandWCloses() {
        let state = WindowState(app: app)
        // No window with tabs has the keyboard (Settings, About): that window closes.
        guard case .keyWindow = app.closeTarget else { Issue.record("no active window: \(app.closeTarget)"); return }

        app.setActive(state, true)
        guard case .front(let front) = app.closeTarget else { Issue.record("an active window: \(app.closeTarget)"); return }
        #expect(front === state)

        // Under a sheet nothing closes: not the tab beneath it, and not the window either.
        state.present(.welcome)
        guard case .nothing = app.closeTarget else { Issue.record("under a sheet: \(app.closeTarget)"); return }
    }

    @Test func anOpenWindowIsCountedUntilItCloses() {
        let state = WindowState(app: app), other = WindowState(app: app)
        #expect(app.hidesDockIcon)
        app.add(state)
        app.add(other)
        #expect(app.windows.count == 2)
        #expect(!app.hidesDockIcon)

        app.setActive(state, true)
        app.windowClosed(state)
        #expect(app.windows.count == 1)
        #expect(app.windows.first === other)
        // A closed window is no longer the one commands act on.
        #expect(app.activeWindowState == nil)

        app.windowClosed(other)
        #expect(app.windows.isEmpty)
        #expect(app.hidesDockIcon)
    }
}

/// What ⌘W and a tab's close button do before a tab goes.
@Suite struct ClosingTests {
    private func front(pickingHost: Bool = false, fileOpen: Bool = false, browsingFiles: Bool = false,
                       viewingOutput: Bool = false, showingVariables: Bool = false) -> WindowState.Front {
        WindowState.front(pickingHost: pickingHost, fileOpen: fileOpen, browsingFiles: browsingFiles,
                          viewingOutput: viewingOutput, showingVariables: showingVariables)
    }

    @Test func commandWClosesWhatIsOnTopFirst() {
        // Everything open at once: each ⌘W takes the topmost off.
        #expect(front(pickingHost: true, fileOpen: true, browsingFiles: true, viewingOutput: true, showingVariables: true) == .hostPicker)
        #expect(front(fileOpen: true, browsingFiles: true, viewingOutput: true, showingVariables: true) == .file)
        #expect(front(browsingFiles: true, viewingOutput: true, showingVariables: true) == .fileBrowser)
        #expect(front(viewingOutput: true, showingVariables: true) == .output)
        #expect(front(showingVariables: true) == .variables)
        #expect(front() == .tab)
    }

    @Test func theHostPickerGoesBeforeTheTabBeneathIt() {
        #expect(front(pickingHost: true) == .hostPicker)
    }

    @Test func aFileWithUnsavedChangesAsksBeforeAnythingElse() {
        #expect(WindowState.closeStep(unsavedFile: true, busy: false, confirmsBusy: true) == .askAboutFile)
        #expect(WindowState.closeStep(unsavedFile: true, busy: true, confirmsBusy: true) == .askAboutFile)
        // Unsaved changes are asked about whatever the setting about running commands says.
        #expect(WindowState.closeStep(unsavedFile: true, busy: true, confirmsBusy: false) == .askAboutFile)
    }

    @Test func aRunningCommandAsksOnlyIfThePersonWantsThat() {
        #expect(WindowState.closeStep(unsavedFile: false, busy: true, confirmsBusy: true) == .askAboutProgram)
        #expect(WindowState.closeStep(unsavedFile: false, busy: true, confirmsBusy: false) == .close)
        #expect(WindowState.closeStep(unsavedFile: false, busy: false, confirmsBusy: true) == .close)
    }

    @Test func quittingAsksOnlyWhenItWouldLoseSomething() {
        #expect(AppModel.quitWarning(busyTabs: 0, unsavedFiles: 0) == nil)
        #expect(AppModel.quitWarning(busyTabs: 1, unsavedFiles: 0) == "A command is still running in one tab. Quitting ends it.")
        #expect(AppModel.quitWarning(busyTabs: 3, unsavedFiles: 0) == "Commands are still running in 3 tabs. Quitting ends them.")
        #expect(AppModel.quitWarning(busyTabs: 0, unsavedFiles: 1) == "A file open in the editor has changes that aren't saved. Quitting loses them.")
        #expect(AppModel.quitWarning(busyTabs: 0, unsavedFiles: 2) == "2 files open in the editor have changes that aren't saved. Quitting loses them.")
    }

    @Test func quittingNamesBothWhenBothWouldBeLost() throws {
        let warning = try #require(AppModel.quitWarning(busyTabs: 2, unsavedFiles: 1))
        #expect(warning.contains("still running in 2 tabs"))
        #expect(warning.contains("changes that aren't saved"))
    }
}

@Suite struct DockPresenceTests {
    @Test func theDockIconGoesOnlyWithNoWindowsAndBothSettingsOn() {
        #expect(AppModel.hidesDockIcon(windowCount: 0, quickTerminalEnabled: true, hideDockWithoutWindows: true))
        #expect(!AppModel.hidesDockIcon(windowCount: 1, quickTerminalEnabled: true, hideDockWithoutWindows: true))
        // Without the Quick Terminal's hotkey there would be no way back to the app.
        #expect(!AppModel.hidesDockIcon(windowCount: 0, quickTerminalEnabled: false, hideDockWithoutWindows: true))
        #expect(!AppModel.hidesDockIcon(windowCount: 0, quickTerminalEnabled: true, hideDockWithoutWindows: false))
    }

    @MainActor
    @Test func theSettingsDecideItForTheModel() {
        let settings = AppSettings(storage: MemorySettings())
        let app = AppModel(settings: settings)
        #expect(app.hidesDockIcon)
        settings.hideDockWithoutWindows = false
        #expect(!app.hidesDockIcon)
        settings.hideDockWithoutWindows = true
        settings.quickTerminalEnabled = false
        #expect(!app.hidesDockIcon)
    }
}

#if DEBUG
import AppKit
import Carbon.HIToolbox

/// The debug driver's `key` steps: which key, with what held.
@Suite struct DebugDriverKeyTests {
    /// A US keyboard, whatever layout the Mac running the tests uses.
    private func stroke(_ spec: String) -> (code: CGKeyCode, flags: CGEventFlags)? {
        DebugDriver.keyStroke(spec) { name, _ in DebugDriver.namedKeys[name] ?? DebugDriver.ansiKeys[name] }
    }

    @Test func aShortcutIsItsKeyWithTheModifiersHeld() throws {
        let newTab = try #require(stroke("cmd+t"))
        #expect(newTab.code == CGKeyCode(kVK_ANSI_T))
        #expect(newTab.flags == .maskCommand)

        // ⇧⌘T is not ⌘T: the Shift is in the event, where the menu bar looks for it.
        let newTabOn = try #require(stroke("shift+cmd+t"))
        #expect(newTabOn.code == CGKeyCode(kVK_ANSI_T))
        #expect(newTabOn.flags == [.maskCommand, .maskShift])

        #expect(try #require(stroke("cmd+w")).code == CGKeyCode(kVK_ANSI_W))
        #expect(try #require(stroke("cmd+1")).code == CGKeyCode(kVK_ANSI_1))
        #expect(try #require(stroke("cmd+,")).code == CGKeyCode(kVK_ANSI_Comma))
        #expect(try #require(stroke("cmd+.")).code == CGKeyCode(kVK_ANSI_Period))
        #expect(try #require(stroke("alt+cmd+.")).flags == [.maskCommand, .maskAlternate])
        #expect(try #require(stroke("opt+ctrl+k")).flags == [.maskAlternate, .maskControl])
        #expect(try #require(stroke("shift+cmd+]")).code == CGKeyCode(kVK_ANSI_RightBracket))
    }

    @Test func theNamedKeysAndSingleLetters() throws {
        #expect(try #require(stroke("esc")).code == CGKeyCode(kVK_Escape))
        #expect(try #require(stroke("return")).code == CGKeyCode(kVK_Return))
        #expect(try #require(stroke("cmd+return")).flags == .maskCommand)
        #expect(try #require(stroke("tab")).code == CGKeyCode(kVK_Tab))
        #expect(try #require(stroke("delete")).code == CGKeyCode(kVK_Delete))
        #expect(try #require(stroke("space")).code == CGKeyCode(kVK_Space))
        #expect(try #require(stroke("ESC")).code == CGKeyCode(kVK_Escape))

        let k = try #require(stroke("k"))
        #expect(k.code == CGKeyCode(kVK_ANSI_K))
        #expect(k.flags == [])
        // A capital letter is its key with Shift.
        let capital = try #require(stroke("K"))
        #expect(capital.code == CGKeyCode(kVK_ANSI_K))
        #expect(capital.flags == .maskShift)
    }

    @Test func theArrowKeysCarryWhatTheKeyboardSendsWithThem() throws {
        for (name, code) in [("up", kVK_UpArrow), ("down", kVK_DownArrow), ("left", kVK_LeftArrow), ("right", kVK_RightArrow)] {
            let arrow = try #require(stroke(name))
            #expect(arrow.code == CGKeyCode(code))
            #expect(arrow.flags == [.maskNumericPad, .maskSecondaryFn])
        }
    }

    @Test func aKeyThatIsNoKeyIsRefused() {
        #expect(stroke("cmd+nosuchkey") == nil)
        #expect(stroke("") == nil)
    }

    @Test func everyLetterAndDigitHasAKeyOfItsOwn() {
        for character in "abcdefghijklmnopqrstuvwxyz0123456789" {
            #expect(DebugDriver.ansiKeys[String(character)] != nil, "\(character)")
        }
        #expect(Set(DebugDriver.ansiKeys.values).count == DebugDriver.ansiKeys.count)
    }

    @Test func theEventsAreAKeyGoingDownAndComingUpWithThoseModifiers() throws {
        let stroke = try #require(stroke("shift+cmd+t"))
        let events = DebugDriver.keyEvents(code: stroke.code, flags: stroke.flags)
        try #require(events.count == 2)
        #expect(events.map(\.type) == [.keyDown, .keyUp])
        for event in events {
            #expect(event.keyCode == UInt16(kVK_ANSI_T))
            #expect(event.modifierFlags.intersection([.command, .shift, .option, .control]) == [.command, .shift])
        }
    }
}
#endif
