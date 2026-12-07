import Foundation
import Testing
@testable import Swiftty

/// Swiftty's own list of hosts, as the preferences keep it.
@MainActor
@Suite struct HostListTests {
    @Test func noSavedListIsAnEmptyOne() {
        #expect(HostListStore(storage: MemorySettings()).load() == HostListStore.Loaded())
    }

    @Test func whatIsSavedComesBack() {
        let store = HostListStore(storage: MemorySettings())
        store.save(["devbox", "vps"])
        #expect(store.load() == HostListStore.Loaded(hosts: ["devbox", "vps"]))
    }

    @Test func theHostsEarlierVersionsKeptAreNotOnTheList() {
        // What versions up to 0.6.0 wrote under "hosts": the list starts empty, and what
        // they wrote is left where it is.
        let earlier = Data(#"[{"name":"Dev box","destination":"me@devbox"}]"#.utf8)
        let storage = MemorySettings()
        storage.set(earlier, forKey: "hosts")
        let settings = AppSettings(storage: storage)
        #expect(settings.hostList.isEmpty)
        #expect(settings.hostListProblem == nil)
        #expect(storage.values["hosts"] as? Data == earlier)
    }

    @Test func aListThatCantBeReadIsKeptAndSaidSo() {
        let storage = MemorySettings()
        storage.set("devbox", forKey: HostListStore.key)
        let store = HostListStore(storage: storage)

        let loaded = store.load()
        #expect(loaded.hosts.isEmpty)
        #expect(loaded.problem != nil)
        #expect(storage.values[HostListStore.unreadableKey] as? String == "devbox")

        // Saving a new list writes over the damaged one, not over the copy that was kept.
        store.save(["vps"])
        #expect(store.load() == HostListStore.Loaded(hosts: ["vps"]))
        #expect(storage.values[HostListStore.unreadableKey] as? String == "devbox")
    }

    @Test func theSettingsReadTheListAndSaveEveryChange() {
        let storage = MemorySettings()
        let settings = AppSettings(storage: storage)
        settings.hostList.append("devbox")
        settings.hostList.append("vps")
        #expect(AppSettings(storage: storage).hostList == ["devbox", "vps"])
        settings.hostList.removeAll()
        #expect(AppSettings(storage: storage).hostList.isEmpty)
    }

    @Test func theSettingsSayWhenTheListCouldntBeReadUntilOneIsSaved() {
        let storage = MemorySettings()
        storage.set(Data("not a list".utf8), forKey: HostListStore.key)
        let settings = AppSettings(storage: storage)
        #expect(settings.hostList.isEmpty)
        #expect(settings.hostListProblem != nil)

        // A list saved after that is a good one: there is nothing wrong any more.
        settings.hostList.append("devbox")
        #expect(settings.hostListProblem == nil)
        #expect(AppSettings(storage: storage).hostListProblem == nil)
    }

    @Test func settingsWithNothingStoredHaveTheirDefaults() {
        let settings = AppSettings(storage: MemorySettings())
        #expect(settings.optionIsMeta)
        #expect(settings.confirmCloseBusy)
        #expect(settings.quickTerminalEnabled)
        #expect(settings.hideDockWithoutWindows)
        #expect(!settings.onboardingDone)
        #expect(!settings.startupFileOffered)
        #expect(settings.notesSeenFor == nil)
        #expect(settings.hotkey == .default)
    }

    @Test func settingsComeBackAsTheyWereSet() {
        let storage = MemorySettings()
        let settings = AppSettings(storage: storage)
        settings.confirmCloseBusy = false
        settings.hideDockWithoutWindows = false
        settings.onboardingDone = true
        settings.notesSeenFor = "0.5.0"
        settings.hotkey = Hotkey(keyCode: 49, modifiers: 1 << 20)

        let again = AppSettings(storage: storage)
        #expect(!again.confirmCloseBusy)
        #expect(!again.hideDockWithoutWindows)
        #expect(again.onboardingDone)
        #expect(again.notesSeenFor == "0.5.0")
        #expect(again.hotkey == Hotkey(keyCode: 49, modifiers: 1 << 20))
        // Someone who finished the welcome before there were release notes has seen none.
        storage.set(nil, forKey: "notesSeenFor")
        #expect(AppSettings(storage: storage).notesSeenFor == "")
    }
}
