import Foundation
import Testing
@testable import Swiftty

/// The hosts added in Swiftty, as the preferences keep them.
@MainActor
@Suite struct SavedHostsTests {
    private let devbox = SavedHost(name: "Dev box", destination: "me@devbox")
    private let vps = SavedHost(name: "vps", destination: "vps")
    /// What versions before this one wrote under "hosts".
    private let earlierList = Data(#"[{"name":"Dev box","destination":"me@devbox"}]"#.utf8)

    @Test func noSavedListIsAnEmptyOne() {
        #expect(SavedHostsStore(storage: MemorySettings()).load() == SavedHostsStore.Loaded())
    }

    @Test func whatIsSavedComesBack() throws {
        let store = SavedHostsStore(storage: MemorySettings())
        try store.save([devbox, vps])
        #expect(store.load() == SavedHostsStore.Loaded(hosts: [devbox, vps]))
    }

    @Test func theListEarlierVersionsWroteIsStillRead() {
        let storage = MemorySettings()
        storage.set(earlierList, forKey: "hosts")
        #expect(SavedHostsStore(storage: storage).load().hosts == [devbox])
    }

    @Test func aListThatCantBeReadIsKeptAndSaidSo() throws {
        let storage = MemorySettings()
        let damaged = Data("[{\"name\":".utf8)
        storage.set(damaged, forKey: SavedHostsStore.key)
        let store = SavedHostsStore(storage: storage)

        let loaded = store.load()
        #expect(loaded.hosts.isEmpty)
        #expect(loaded.problem != nil)
        #expect(storage.values[SavedHostsStore.unreadableKey] as? Data == damaged)

        // Saving a new list writes over the damaged one, not over the copy that was kept.
        try store.save([devbox])
        #expect(store.load() == SavedHostsStore.Loaded(hosts: [devbox]))
        #expect(storage.values[SavedHostsStore.unreadableKey] as? Data == damaged)
    }

    @Test func somethingThatIsNoListAtAllIsKeptToo() {
        let storage = MemorySettings()
        storage.set("me@devbox", forKey: SavedHostsStore.key)
        let loaded = SavedHostsStore(storage: storage).load()
        #expect(loaded.hosts.isEmpty)
        #expect(loaded.problem != nil)
        #expect(storage.values[SavedHostsStore.unreadableKey] as? String == "me@devbox")
    }

    @Test func theSettingsReadTheListAndSaveEveryChange() {
        let storage = MemorySettings()
        storage.set(earlierList, forKey: "hosts")
        let settings = AppSettings(storage: storage)
        #expect(settings.savedHosts == [devbox])
        #expect(settings.savedHostsProblem == nil)

        settings.savedHosts.append(vps)
        #expect(AppSettings(storage: storage).savedHosts == [devbox, vps])
        settings.savedHosts.removeAll()
        #expect(AppSettings(storage: storage).savedHosts.isEmpty)
    }

    @Test func theSettingsSayWhenTheListCouldntBeReadUntilOneIsSaved() {
        let storage = MemorySettings()
        storage.set(Data("not json".utf8), forKey: "hosts")
        let settings = AppSettings(storage: storage)
        #expect(settings.savedHosts.isEmpty)
        #expect(settings.savedHostsProblem != nil)

        // A list saved after that is a good one: there is nothing wrong any more.
        settings.savedHosts.append(devbox)
        #expect(settings.savedHostsProblem == nil)
        #expect(AppSettings(storage: storage).savedHostsProblem == nil)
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

    @Test func addingAndRemovingAHostGoesThroughTheSettings() throws {
        let settings = AppSettings(storage: MemorySettings())
        let app = AppModel(settings: settings)
        // A name no ssh config has.
        let destination = "swiftty-test-" + UUID().uuidString.lowercased()
        try app.addHost(name: "", destination: "ssh://" + destination)
        #expect(settings.savedHosts == [SavedHost(name: destination, destination: destination)])
        let host = try #require(app.host("ssh:" + destination))
        #expect(host.source == .added)

        #expect(throws: AppModel.HostError.self) { try app.addHost(name: "again", destination: destination) }
        #expect(throws: AppModel.HostError.self) { try app.addHost(name: "", destination: "-oProxyCommand=evil") }
        #expect(settings.savedHosts.count == 1)

        app.removeHost(host)
        #expect(settings.savedHosts.isEmpty)
        #expect(app.host("ssh:" + destination) == nil)
    }
}
