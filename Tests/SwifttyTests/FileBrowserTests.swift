import Foundation
import Testing
@testable import Swiftty

@MainActor @Suite struct FileBrowserTests {
    /// A machine with a few folders, which notes where the tab was taken and what was looked at.
    @MainActor final class Machine {
        var folders: [String: [DirectoryEntry]] = [
            "/": [.init(name: "home", isDirectory: true), .init(name: "etc", isDirectory: true)],
            "/home": [.init(name: "me", isDirectory: true)],
            "/home/me": [
                .init(name: "notes.txt", isDirectory: false), .init(name: "Projects", isDirectory: true),
                .init(name: ".config", isDirectory: true), .init(name: "file10.txt", isDirectory: false),
                .init(name: "file2.txt", isDirectory: false), .init(name: "apps", isDirectory: true),
                .init(name: ".zshrc", isDirectory: false), .init(name: "run.sh", isDirectory: false, isExecutable: true),
            ],
            "/home/me/Projects": [],
        ]
        var locked: Set<String> = []
        var went: [String] = []
        var viewed: [String] = []
        var closed = 0

        var tab: FileBrowser.Tab {
            FileBrowser.Tab(
                list: { self.folders[$0] },
                goTo: { folder in
                    if self.locked.contains(folder) { return "No permission to open " + folder }
                    self.went.append(folder)
                    return nil
                },
                view: { file in
                    if file.hasSuffix(".sh") { return "can't be shown" }
                    self.viewed.append(file)
                    return nil
                },
                close: { self.closed += 1 },
                home: "/home/me", machineName: "This Mac")
        }
    }

    @Test func listsFoldersFirstInFindersOrder() async {
        let machine = Machine()
        let browser = FileBrowser(folder: "/home/me", tab: machine.tab)
        #expect(browser.isLoading && browser.items.isEmpty)
        await browser.load()
        // Folders first, names as Finder orders them (2 before 10, case aside), no dot files.
        #expect(browser.items.map(\.name) == ["apps", "Projects", "file2.txt", "file10.txt", "notes.txt", "run.sh"])
        #expect(browser.items.map(\.isFolder) == [true, true, false, false, false, false] && !browser.isLoading)
        #expect(browser.items[0].path == "/home/me/apps" && browser.items.last?.isProgram == true)
        browser.showsHidden = true
        #expect(browser.items.map(\.name).prefix(3) == [".config", "apps", "Projects"] && browser.items.contains { $0.name == ".zshrc" })
        #expect(browser.name == "me" && browser.parent == "/home")
    }

    @Test func aFolderTakesTheTabAlongAndAFileIsLookedAt() async {
        let machine = Machine()
        let browser = FileBrowser(folder: "/home/me", tab: machine.tab)
        await browser.load()
        await browser.open(browser.items[1])   // Projects
        #expect(browser.folder == "/home/me/Projects" && machine.went == ["/home/me/Projects"] && browser.items.isEmpty && !browser.isLoading)
        await browser.up()
        #expect(browser.folder == "/home/me" && machine.went.last == "/home/me" && browser.items.count == 6)
        await browser.open(browser.items[4])   // notes.txt
        #expect(machine.viewed == ["/home/me/notes.txt"] && browser.folder == "/home/me" && browser.problem == nil)
        // What can't be shown, or gone into, is said, and the browser stays where it is.
        await browser.open(browser.items[5])
        #expect(browser.problem == "can't be shown")
        machine.locked = ["/home/me/apps"]
        await browser.open(browser.items[0])
        #expect(browser.folder == "/home/me" && browser.problem == "No permission to open /home/me/apps" && browser.items.count == 6)
        browser.close()
        #expect(machine.closed == 1 && browser.start == "/home/me")
    }

    @Test func thePathAlongTheBottom() async {
        let machine = Machine()
        let browser = FileBrowser(folder: "/home/me/Projects", tab: machine.tab)
        #expect(browser.crumbs.map(\.name) == ["This Mac", "home", "me", "Projects"])
        #expect(browser.crumbs.map(\.path) == ["/", "/home", "/home/me", "/home/me/Projects"])
        // A step of it is a click away; at the top there is nowhere further up.
        await browser.go(to: browser.crumbs[1].path)
        #expect(browser.folder == "/home" && browser.items.map(\.name) == ["me"])
        await browser.go(to: "/")
        #expect(browser.name == "/" && browser.parent == nil && browser.crumbs.count == 1 && browser.items.map(\.path) == ["/etc", "/home"])
        await browser.up()
        #expect(browser.folder == "/" && machine.went == ["/home", "/"])
        // A folder that can't be read says so.
        machine.folders["/etc"] = nil
        await browser.go(to: "/etc")
        #expect(browser.folder == "/etc" && browser.items.isEmpty && browser.problem == "Can't read this folder")
    }

    @Test func aPillCanRunACommand() async throws {
        let plugin = try PluginScript(source: #"""
        swiftty.plugin({ id: "p", activate() { swiftty.on("prompt", tab => tab.setPills([
          { text: "folder", run: "browse" }, { text: "plain" }])); } });
        """#)
        plugin.activate()
        let pills = await pillsAtPrompt([plugin], testTab())
        #expect(pills.map(\.run) == ["browse", nil])
        // The folder pill of the plugin every install starts with opens the browser.
        let core = try repositoryPlugin("core")
        core.activate()
        #expect(await pillsAtPrompt([core], testTab()).first { $0.id == "core.cwd" }?.run == "browse")
    }
}
