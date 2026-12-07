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
        /// Folders that take a while to read.
        var slow: Set<String> = []
        var went: [String] = []
        /// The folders that were read, in order.
        var read: [String] = []
        /// Runs while a folder is being read, before the answer is there.
        var whileReading: () -> Void = {}
        var viewed: [String] = []
        var viewedBeside: [String] = []
        var closed = 0

        var tab: FileBrowser.Tab {
            FileBrowser.Tab(
                list: { folder in
                    if self.slow.contains(folder) { for _ in 0..<50 { await Task.yield() } }
                    self.read.append(folder)
                    self.whileReading()
                    return self.folders[folder]
                },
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
                viewBeside: { file in
                    if file.hasSuffix(".sh") { return "can't be shown" }
                    self.viewedBeside.append(file)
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
        await browser.load().value
        // Folders first, names as Finder orders them (2 before 10, case aside), no dot files.
        #expect(browser.items.map(\.name) == ["apps", "Projects", "file2.txt", "file10.txt", "notes.txt", "run.sh"])
        #expect(browser.items.map(\.isFolder) == [true, true, false, false, false, false] && !browser.isLoading)
        #expect(browser.items[0].path == "/home/me/apps" && browser.items.last?.isProgram == true)
        browser.showsHidden = true
        #expect(browser.items.map(\.name).prefix(3) == [".config", "apps", "Projects"] && browser.items.contains { $0.name == ".zshrc" })
        #expect(browser.name == "me" && browser.parent == "/home")
    }

    @Test func aFolderIsLookedIntoAndAFileIsLookedAt() async {
        let machine = Machine()
        let browser = FileBrowser(folder: "/home/me", tab: machine.tab)
        await browser.load().value
        await browser.open(browser.items[1]).value   // Projects
        // The shell stays where it is: looking around doesn't take it along.
        #expect(browser.folder == "/home/me/Projects" && machine.went.isEmpty && browser.items.isEmpty && !browser.isLoading)
        await browser.up().value
        #expect(browser.folder == "/home/me" && browser.items.count == 6)
        await browser.open(browser.items[4]).value   // notes.txt
        #expect(machine.viewed == ["/home/me/notes.txt"] && browser.folder == "/home/me" && browser.problem == nil)
        // What can't be shown is said, and the browser stays where it is.
        await browser.open(browser.items[5]).value
        #expect(browser.problem == "can't be shown")
        browser.close()
        #expect(machine.closed == 1 && machine.went.isEmpty && browser.start == "/home/me")
    }

    @Test func goHereTakesTheShellAlongAndIsDone() async {
        let machine = Machine()
        let browser = FileBrowser(folder: "/home/me", tab: machine.tab)
        await browser.load().value
        await browser.open(browser.items[1]).value   // Projects
        await browser.goHere().value
        #expect(machine.went == ["/home/me/Projects"] && machine.closed == 1)
    }

    @Test func aFolderTheShellCannotGoToSaysSoAndTheBrowserStays() async {
        let machine = Machine()
        machine.locked = ["/home/me/apps"]
        let browser = FileBrowser(folder: "/home/me", tab: machine.tab)
        await browser.load().value
        await browser.open(browser.items[0]).value   // apps
        await browser.goHere().value
        #expect(machine.went.isEmpty && machine.closed == 0 && browser.folder == "/home/me/apps")
        #expect(browser.problem == "No permission to open /home/me/apps")
    }

    @Test func aFileCanBeShownBesideAndAFolderIsLookedIntoAllTheSame() async {
        let machine = Machine()
        let browser = FileBrowser(folder: "/home/me", tab: machine.tab)
        await browser.load().value
        await browser.openBeside(browser.items[4]).value   // notes.txt
        #expect(machine.viewedBeside == ["/home/me/notes.txt"] && machine.viewed.isEmpty && machine.closed == 0)
        await browser.openBeside(browser.items[5]).value   // run.sh
        #expect(browser.problem == "can't be shown")
        await browser.openBeside(browser.items[1]).value   // Projects
        #expect(browser.folder == "/home/me/Projects" && machine.viewedBeside.count == 1)
    }

    @Test func thePathAlongTheBottom() async {
        let machine = Machine()
        let browser = FileBrowser(folder: "/home/me/Projects", tab: machine.tab)
        #expect(browser.crumbs.map(\.name) == ["This Mac", "home", "me", "Projects"])
        #expect(browser.crumbs.map(\.path) == ["/", "/home", "/home/me", "/home/me/Projects"])
        // A step of it is a click away; at the top there is nowhere further up.
        await browser.go(to: browser.crumbs[1].path).value
        #expect(browser.folder == "/home" && browser.items.map(\.name) == ["me"])
        await browser.go(to: "/").value
        #expect(browser.name == "/" && browser.parent == nil && browser.crumbs.count == 1 && browser.items.map(\.path) == ["/etc", "/home"])
        await browser.up().value
        #expect(browser.folder == "/" && machine.went.isEmpty)
        // A folder that can't be read says so.
        machine.folders["/etc"] = nil
        await browser.go(to: "/etc").value
        #expect(browser.folder == "/etc" && browser.items.isEmpty && browser.problem == "Can't read this folder")
    }

    @Test func clicksAreDoneOneAtATime() async {
        let machine = Machine()
        machine.slow = ["/home"]
        let browser = FileBrowser(folder: "/home/me", tab: machine.tab)
        // The folder is read, then two fast clicks: on a folder that takes a while to read, and on another.
        browser.load()
        browser.go(to: "/home")
        await browser.go(to: "/").value
        // The second waited for the first: both were read in that order, and the browser shows where it is.
        #expect(machine.read == ["/home/me", "/home", "/"])
        #expect(browser.folder == "/" && browser.items.map(\.path) == ["/etc", "/home"] && !browser.isLoading)
        // Going up twice in a row is two steps, each from where the one before it came to.
        await browser.go(to: "/home/me/Projects").value
        browser.up()
        await browser.up().value
        #expect(browser.folder == "/home" && browser.items.map(\.name) == ["me"])
    }

    @Test func aClosedBrowserDoesNothingMore() async {
        // Closed before what was clicked has started: none of it is done.
        var machine = Machine()
        var browser = FileBrowser(folder: "/home/me", tab: machine.tab)
        var first = browser.go(to: "/home")
        var second = browser.open(.init(name: "notes.txt", path: "/home/me/notes.txt", isFolder: false))
        browser.close()
        await first.value
        await second.value
        #expect(machine.closed == 1 && machine.went.isEmpty && machine.viewed.isEmpty && machine.read.isEmpty && browser.folder == "/home/me")

        // Closed while a folder is being read: nothing more is read, and what was clicked
        // after it stays undone.
        machine = Machine()
        browser = FileBrowser(folder: "/home/me", tab: machine.tab)
        await browser.load().value
        machine.whileReading = { [browser] in browser.close() }
        first = browser.go(to: "/home")
        second = browser.go(to: "/")
        let third = browser.open(.init(name: "notes.txt", path: "/home/me/notes.txt", isFolder: false))
        await first.value
        await second.value
        await third.value
        #expect(machine.closed == 1 && machine.went.isEmpty && machine.read == ["/home/me", "/home"] && machine.viewed.isEmpty)
        #expect(browser.items.isEmpty && browser.problem == nil)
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
