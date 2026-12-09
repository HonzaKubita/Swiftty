import Foundation
import Testing
@testable import Swiftty

private let files: [String: [DirectoryEntry]] = [
    "/work": [
        .init(name: "src", isDirectory: true), .init(name: "My Folder", isDirectory: true),
        .init(name: "README.md", isDirectory: false), .init(name: ".hidden", isDirectory: false),
        .init(name: "readme.txt", isDirectory: false),
    ],
    "/work/My Folder/": [.init(name: "a (1).txt", isDirectory: false)],
    "/home/me/": [.init(name: "projects", isDirectory: true)],
    "/bin": [.init(name: "ls", isDirectory: false, isExecutable: true),
             .init(name: "lsof", isDirectory: false, isExecutable: true),
             .init(name: "notes", isDirectory: false)],
]

private let host = HostFiles(id: "test", isLocal: true) { directory, prefix, _ in
    files[directory]?.filter { $0.name.lowercased().hasPrefix(prefix.lowercased()) }
}

/// An open tab whose machine answers from what the test says: what `git <subcommand>`
/// prints, what files hold, which folders a folder has.
@MainActor
func testTab(git: [String: String] = [:], files texts: [String: String] = [:], folders: [String: [String]] = [:]) -> PluginTab {
    let shell = ShellSnapshot(cwd: "/work", home: "/home/me", isLocal: true, lastExitCode: nil, environment: ["PATH": "/bin"])
    let tab = PluginTab(snapshot: shell, hostName: "test", machine: PluginTab.Machine(
        run: { arguments, _, _ in
            guard arguments.first == "git", arguments.count > 1, let out = git[arguments[1]] else { return .init(code: 1, out: "") }
            return .init(code: 0, out: out)
        },
        read: { texts[$0] },
        list: { folder in folders[folder]?.map { DirectoryEntry(name: $0, isDirectory: true) } }))
    tab.open()
    return tab
}

/// A plugin from the swiftty-plugins repository, which is expected next to this one.
@MainActor
func repositoryPlugin(_ id: String) throws -> PluginScript {
    let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("swiftty-plugins/plugins/\(id).js")
    try #require(FileManager.default.fileExists(atPath: file.path), "check out swiftty-plugins next to Swiftty")
    return try PluginScript(contentsOf: file)
}

/// The plugins a new install starts with, switched on.
@MainActor
func defaultPlugins() throws -> [PluginScript] {
    let plugins = try ["core", "git", "conda"].map(repositoryPlugin)
    plugins.forEach { $0.activate() }
    return plugins
}

/// What plugins show in a tab once it waits for a command, in their order.
@MainActor
func pillsAtPrompt(_ plugins: [PluginScript], _ tab: PluginTab) async -> [StatusPill] {
    for plugin in plugins { await plugin.dispatch(.prompt, to: tab) }
    return plugins.sorted { $0.order < $1.order }.flatMap { tab.pills(of: $0.id) }
}

@MainActor
private func complete(_ text: String, on tab: PluginTab? = nil) async throws -> [Completion] {
    let tab = tab ?? testTab()
    let plugins = try defaultPlugins()
    _ = await pillsAtPrompt(plugins, tab)   // the plugins look at the tab first, as after a command
    let engine = CompletionEngine(specs: plugins.flatMap(\.commands))
    return await engine.completions(text: text, caret: (text as NSString).length, shell: tab.snapshot, host: host).items
}

@MainActor @Suite struct CommandHistoryTests {
    private let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("SwifttyHistory-" + UUID().uuidString, isDirectory: true)

    @Test func eachMachineHasItsOwn() {
        let histories = CommandHistories(folder: folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        let here = histories.of(machine: HostModel.localId)
        let there = histories.of(machine: "ssh:me@server")
        here.add("make deploy")
        #expect(histories.of(machine: HostModel.localId) === here)
        #expect(here.suggestion(for: "make") == "make deploy")
        #expect(there.entries.isEmpty && there.suggestion(for: "make") == nil)
        #expect(histories.file(for: "ssh:me@server").lastPathComponent == "ssh%3Ame@server.json")
    }

    @Test func comesBackAfterARelaunch() {
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = CommandHistories(folder: folder)
        first.of(machine: "ssh:a").add("ls")
        first.of(machine: "ssh:a").add("echo a\nb")
        first.of(machine: "ssh:b").add("top")
        CommandHistory.finishSaving()
        let again = CommandHistories(folder: folder)
        #expect(again.of(machine: "ssh:a").entries == ["ls", "echo a\nb"])
        #expect(again.of(machine: "ssh:b").entries == ["top"])
        #expect(again.of(machine: HostModel.localId).entries.isEmpty)
    }

    @Test func keepsOnlyTheNewest() {
        let history = CommandHistory(limit: 3)
        for n in 0...3 { history.add("echo \(n)") }
        #expect(history.entries == ["echo 1", "echo 2", "echo 3"])
    }
}

@Suite struct CommandLineTests {
    @Test func splitsWords() {
        let line = CommandLine.parse("git checkout ma", caret: 15)
        #expect(line.words == ["git", "checkout"])
        #expect(line.current == "ma")
        #expect(line.range == NSRange(location: 13, length: 2))
    }

    @Test func escapedSpaceStaysInOneWord() {
        let text = #"cd My\ Folder/su"#
        let line = CommandLine.parse(text, caret: (text as NSString).length)
        #expect(line.words == ["cd"])
        #expect(line.current == "My Folder/su")
        #expect(line.range.location == 3)
    }

    @Test func quotesGroupWords() {
        let text = #"cat "a b" 'c d' "e"#
        let line = CommandLine.parse(text, caret: (text as NSString).length)
        #expect(line.words == ["cat", "a b", "c d"])
        #expect(line.current == "e")
    }

    @Test func pipeStartsANewCommand() {
        let line = CommandLine.parse("ls | gre", caret: 8)
        #expect(line.words == [])
        #expect(line.current == "gre")
    }

    @Test func caretInTheMiddle() {
        let line = CommandLine.parse("cd src other", caret: 5)
        #expect(line.current == "sr")
        #expect(line.range == NSRange(location: 3, length: 2))
    }

    @Test func escaping() {
        #expect(ShellWords.escape("a (1).txt") == #"a\ \(1\).txt"#)
        #expect(ShellWords.escape("it's") == #"it\'s"#)
        #expect(ShellWords.escape("~x") == #"\~x"#)
        #expect(ShellWords.escape("origin/main") == "origin/main")
        #expect(ShellWords.escape("žluť") == "žluť")
    }

    @Test func wrappers() {
        #expect(CompletionEngine.strippingWrappers(["sudo", "-u", "git"]) == ["git"])
        #expect(CompletionEngine.strippingWrappers(["FOO=1", "env", "git", "status"]) == ["git", "status"])
        #expect(CompletionEngine.strippingWrappers(["sudo"]) == [])
    }
}

@MainActor @Suite struct CompletionEngineTests {
    @Test func commandNamesComeFromPath() async throws {
        let items = try await complete("ls")
        #expect(items.map(\.display) == ["ls", "lsof"])   // "notes" isn't executable
        #expect(items.first?.replacement == "ls ")
    }

    @Test func pluginCommandsAreOffered() async throws {
        let items = try await complete("con")
        #expect(items.contains { $0.display == "conda" && $0.detail != nil })
    }

    @Test func cdListsOnlyFolders() async throws {
        let items = try await complete("cd ")
        #expect(items.map(\.display) == ["My Folder/", "src/"])
        #expect(items.first?.replacement == #"My\ Folder/"#)
    }

    @Test func pathsAfterAnEscapedFolder() async throws {
        let items = try await complete(#"cat My\ Folder/"#)
        #expect(items.map(\.replacement) == [#"My\ Folder/a\ \(1\).txt "#])
    }

    @Test func pathsIgnoreCaseAndHideDotfiles() async throws {
        #expect(try await complete("cat read").map(\.display) == ["readme.txt", "README.md"])
        #expect(try await complete("cat .").map(\.display) == [".hidden"])
    }

    @Test func tildeUsesTheShellsHome() async throws {
        let items = try await complete("cd ~/pro")
        #expect(items.map(\.replacement) == ["~/projects/"])
    }

    @Test func unknownCommandsCompleteFiles() async throws {
        #expect(try await complete("frobnicate s").map(\.display) == ["src/"])
    }

    @Test func gitSubcommands() async throws {
        let items = try await complete("git sw")
        #expect(items.map(\.display) == ["switch"])
        #expect(items.first?.kind == .subcommand)
    }

    @Test func gitBranches() async throws {
        let refs = "refs/heads/main\nrefs/heads/feature/login\nrefs/remotes/origin/HEAD\nrefs/remotes/origin/main"
        let state = testTab(git: ["symbolic-ref": "main\n", "for-each-ref": refs + "\n"])
        #expect(try await complete("git switch ", on: state).map(\.display) == ["main", "feature/login", "origin/main"])
        #expect(try await complete("git switch log", on: state).map(\.display) == ["feature/login"])   // substring match
        #expect(try await complete("git push ", on: state).map(\.display) == ["origin", "main", "feature/login"])
        #expect(try await complete("git branch -d ", on: state).map(\.display) == ["main", "feature/login"])
        #expect(try await complete("sudo git -C /tmp merge ma", on: state).map(\.display) == ["main", "origin/main"])
    }

    @Test func gitOptions() async throws {
        let items = try await complete("git commit --a")
        #expect(items.map(\.display) == ["--all", "--amend"])
    }

    @Test func condaEnvironments() async throws {
        let state = testTab(files: ["~/.conda/environments.txt": "\n/opt/miniforge3\n/opt/miniforge3/envs/robot\n"],
                            folders: ["/home/me/micromamba/envs": ["data"]])
        #expect(try await complete("conda activate ", on: state).map(\.display) == ["base", "robot", "data"])
        #expect(try await complete("mamba install -n ro", on: state).map(\.display) == ["robot"])
        #expect(try await complete("conda env remove --name d", on: state).map(\.display) == ["data"])
        #expect(try await complete("conda deactivate ", on: state).isEmpty)
        #expect(try await complete("conda act", on: state).map(\.display) == ["activate"])
    }
}

@MainActor @Suite struct PillTests {
    @Test func gitAndCondaPills() async throws {
        let plugins = try defaultPlugins()
        var tab = testTab(git: ["symbolic-ref": "main\n", "for-each-ref": ""])
        tab.snapshot.environment["CONDA_DEFAULT_ENV"] = "robot"
        tab.snapshot.cwd = "/home/me/projects"
        tab.snapshot.lastExitCode = 2
        let pills = await pillsAtPrompt(plugins, tab)
        #expect(pills.map(\.text) == ["~/projects", "exit 2", "main", "robot"])
        #expect(pills.map(\.id) == ["core.cwd", "core.exit", "git.head", "conda.env"])
        #expect(pills.map(\.shrinks) == [true, false, false, false])

        // No branch checked out: the commit.
        tab = testTab(git: ["rev-parse": "4ebafeb\n", "for-each-ref": ""])
        tab.snapshot.cwd = "/home/me/projects"
        tab.snapshot.environment["CONDA_DEFAULT_ENV"] = "/opt/envs/thing"
        tab.snapshot.lastExitCode = 0
        #expect(await pillsAtPrompt(plugins, tab).map(\.text) == ["~/projects", "4ebafeb", "thing"])

        tab = testTab()
        tab.snapshot.environment = [:]
        #expect(await pillsAtPrompt(plugins, tab).map(\.id) == ["core.cwd"])
    }

    @Test func aTabsPillsFollowItsEvents() async throws {
        let plugins = try defaultPlugins()
        let tab = testTab(git: ["symbolic-ref": "main\n", "for-each-ref": ""])
        var shown: [[String]] = []
        tab.onPills = { shown.append($0.map(\.text)) }
        tab.keepPills(of: plugins.map(\.id))
        _ = await pillsAtPrompt(plugins, tab)
        #expect(shown.last == ["/work", "main"])
        // Changing folder moves the folder pill at once; activating an environment adds its pill.
        tab.snapshot.cwd = "/home/me"
        for plugin in plugins { await plugin.dispatch(.directoryChanged(from: "/work"), to: tab) }
        #expect(shown.last == ["~", "main"])
        tab.snapshot.environment["CONDA_DEFAULT_ENV"] = "robot"
        for plugin in plugins { await plugin.dispatch(.environmentChanged, to: tab) }
        #expect(shown.last == ["~", "main", "robot"])
        // A plugin that is switched off shows nothing more and hears nothing.
        plugins[1].deactivate()
        tab.keepPills(of: ["core", "conda"])
        #expect(shown.last == ["~", "robot"] && !plugins[1].listens(to: .prompt))
    }
}

@MainActor @Suite struct PluginScriptTests {
    @Test func exampleLoadsAndWorks() async throws {
        let plugin = try PluginScript(source: PluginRegistry.example)
        #expect(plugin.id == "example" && plugin.order == 100)
        plugin.activate()

        let package = #"{ "name": "my-app", "scripts": { "build": "tsc", "test": "jest" } }"#
        let tab = testTab(files: ["package.json": package])
        #expect(await pillsAtPrompt([plugin], tab).map(\.text) == ["my-app"])
        let engine = CompletionEngine(specs: plugin.commands)
        func complete(_ text: String) async -> [Completion] {
            await engine.completions(text: text, caret: (text as NSString).length, shell: tab.snapshot, host: .local).items
        }
        // Its completions come from what it kept on the tab, with what each script runs beside it.
        #expect(await complete("npm run ").map(\.display) == ["build", "test"])
        #expect(await complete("npm run ").map(\.detail) == ["tsc", "jest"])
        #expect(await complete("npm i").map(\.display) == ["install"])
        #expect(await complete("npm install -").map(\.display) == ["-D", "--save-dev"])
        // Outside a project it has nothing to say.
        #expect(await pillsAtPrompt([plugin], testTab()).isEmpty)
    }

    @Test func aPluginHearsWhatHappensInATab() async throws {
        let plugin = try PluginScript(source: #"""
        swiftty.plugin({ id: "log", activate() {
          const note = (tab, text) => { tab.heard = [...(tab.heard || []), text]; tab.setPills([{ text: tab.heard.join(" ") }]); };
          swiftty.on("tabOpened", tab => note(tab, "opened"));
          swiftty.on("commandStarted", (tab, { command }) => note(tab, "start:" + command));
          swiftty.on("commandFinished", (tab, { command, exitCode, seconds }) => note(tab, `end:${command}:${exitCode}:${seconds}`));
          swiftty.on("directoryChanged", (tab, { from }) => note(tab, `${from}>${tab.cwd}`));
          const off = swiftty.on("prompt", tab => { note(tab, "prompt"); off(); });
        } });
        """#)
        // Nothing is heard before it is switched on.
        let tab = testTab()
        await plugin.dispatch(.prompt, to: tab)
        #expect(tab.pills(of: "log").isEmpty && !plugin.listens(to: .prompt))
        plugin.activate()
        #expect(plugin.listens(to: .prompt) && !plugin.listens(to: .environmentChanged))
        await plugin.dispatch(.tabOpened, to: tab)
        await plugin.dispatch(.prompt, to: tab)
        await plugin.dispatch(.commandStarted(command: "make"), to: tab)
        tab.snapshot.cwd = "/tmp"
        await plugin.dispatch(.directoryChanged(from: "/work"), to: tab)
        await plugin.dispatch(.commandFinished(command: "make", exitCode: 2, seconds: 1.5), to: tab)
        await plugin.dispatch(.prompt, to: tab)   // it unsubscribed after the first
        #expect(tab.pills(of: "log").first?.text == "opened prompt start:make /work>/tmp end:make:2:1.5")
        // Another tab is another object: what was kept on the first isn't there.
        let other = testTab()
        await plugin.dispatch(.tabOpened, to: other)
        #expect(other.pills(of: "log").first?.text == "opened")
        // Subscribing while the file is read is a mistake that is said.
        #expect(throws: PluginScript.LoadError.self) { try PluginScript(source: "swiftty.on('prompt', () => {}); swiftty.plugin({ id: 'early' })") }
    }

    @Test func slowHandlersDontPileUp() async throws {
        let plugin = try PluginScript(source: #"""
        swiftty.plugin({ id: "slow", activate() {
          let runs = 0;
          swiftty.on("prompt", async tab => {
            const mine = ++runs;
            await new Promise(done => setTimeout(done, 80));
            tab.setPills([{ text: `run ${mine} in ${tab.cwd}` }]);
          });
        } });
        """#)
        plugin.activate()
        let tab = testTab()
        // Five prompts while the first is still being looked at: it runs twice, the second time for the latest.
        let prompts = ["/work", "/a", "/b", "/c", "/d"].map { folder in
            Task { @MainActor in
                tab.snapshot.cwd = folder
                await plugin.dispatch(.prompt, to: tab)
            }
        }
        for prompt in prompts { await prompt.value }
        #expect(tab.pills(of: "slow").first?.text == "run 2 in /d")
    }

    @Test func aPluginCanAskTheMachineAnything() async throws {
        let plugin = try PluginScript(source: #"""
        swiftty.plugin({
          id: "probe",
          activate() {
            swiftty.on("prompt", async tab => {
              const head = await tab.run("git", "symbolic-ref", "--short", "HEAD");
              const missing = await tab.run("nosuchprogram");
              const folders = await tab.list("~/micromamba/envs");
              swiftty.storage.set("seen", { times: swiftty.storage.get("seen", { times: 0 }).times + 1 });
              const state = { head: head.text, lines: head.lines, ok: [head.ok, missing.ok], code: missing.code,
                     file: await tab.read("notes.txt"), gone: await tab.read("nope"), folders: folders.map(f => f.name),
                     wrote: await tab.write("out.txt", "hi"), tabs: swiftty.tabs.filter(t => t === tab).length,
                     seen: swiftty.storage.get("seen").times, web: (await swiftty.fetch("file:///etc/hosts")).ok,
                     where: [tab.cwd, tab.home, tab.host, tab.isLocal, tab.env.PATH, tab.lastExit, tab.resolve("x"), tab.abbreviate("/home/me/y")] };
              tab.insert("typed");
              state.ran = tab.submit("make");
              tab.setPills([{ text: JSON.stringify(state) }]);
            });
          },
        });
        """#)
        UserDefaults.standard.removeObject(forKey: "pluginStorage.probe")
        defer { UserDefaults.standard.removeObject(forKey: "pluginStorage.probe") }
        plugin.activate()
        let tab = testTab(git: ["symbolic-ref": " main \n"], files: ["notes.txt": "hello"], folders: ["/home/me/micromamba/envs": ["data"]])
        var written: [String: String] = [:], typed = "", submitted: [String] = []
        tab.machine.write = { written[$0] = $1; return true }
        tab.machine.insert = { typed += $0 }
        tab.machine.submit = { submitted.append($0); return true }
        let text = try #require(await pillsAtPrompt([plugin], tab).first?.text)
        let state = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        #expect(state["head"] as? String == "main" && state["lines"] as? [String] == ["main"])
        #expect(state["ok"] as? [Bool] == [true, false] && state["code"] as? Int == 1)
        #expect(state["file"] as? String == "hello" && state["gone"] is NSNull && state["folders"] as? [String] == ["data"])
        #expect(state["wrote"] as? Bool == true && written == ["out.txt": "hi"] && typed == "typed" && submitted == ["make"])
        #expect(state["tabs"] as? Int == 1 && state["seen"] as? Int == 1 && state["web"] as? Bool == false && state["ran"] as? Bool == true)
        let place = try #require(state["where"] as? [Any])
        #expect(place.map { "\($0)" } == ["/work", "/home/me", "test", "1", "/bin", "<null>", "/work/x", "~/y"])
    }

    @Test func mistakesAreExplained() {
        func problem(_ source: String) -> String {
            do { _ = try PluginScript(source: source); return "" } catch { return String(describing: error) }
        }
        #expect(problem("swiftty.plugin({ name: 'x' })").contains("\"id\" must be"))
        #expect(problem("swiftty.plugin({ id: 'Bad Id' })").contains("lowercase"))
        #expect(problem("swiftty.plugin({ id: 'x', commands: [{ name: 'x', arguments: ['nope'] }] })").contains("unknown argument source"))
        #expect(problem("swiftty.plugin({ id: 'x', commands: [{ summary: 'no name' }] })").contains("missing \"name\" at commands[0]"))
        #expect(problem("swiftty.plugin({").contains("SyntaxError"))
        #expect(problem("const x = 1;").contains("never calls swiftty.plugin"))
        #expect(problem("\n\nnothing.here()").contains("line 3"))
        // The way plugins worked before events is pointed to the new one.
        #expect(problem("swiftty.plugin({ id: 'x', pills() { return []; } })").contains("tab.setPills()"))
    }

    @Test func aPluginThatFailsSaysSoAndShowsNothing() async throws {
        let plugin = try PluginScript(source: #"""
        swiftty.plugin({ id: "broken",
          activate() { swiftty.on("prompt", async tab => { throw new Error("no luck"); }); },
          commands: [{ name: "broken", arguments: [() => { missing.thing }] }] });
        """#)
        plugin.activate()
        let tab = testTab()
        #expect(await pillsAtPrompt([plugin], tab).isEmpty)
        #expect(plugin.problem?.contains("no luck") == true)
        let items = await CompletionEngine(specs: plugin.commands).completions(text: "broken ", caret: 7, shell: tab.snapshot, host: .local).items
        #expect(items.isEmpty && plugin.problem?.contains("missing") == true)
    }

    @Test func timersStopWithThePlugin() async throws {
        // (It ticks in its own tab only: other tests' tabs are open at the same time, and
        // what they show is theirs to say.)
        let plugin = try PluginScript(source: #"""
        swiftty.plugin({ id: "ticker", activate() {
          let ticks = 0;
          setInterval(() => {
            ticks += 1;
            for (const tab of swiftty.tabs) if (tab.home === "/home/ticker") tab.setPills([{ text: "tick " + ticks }]);
          }, 50);
        } });
        """#)
        plugin.activate()
        let tab = testTab()
        tab.snapshot.home = "/home/ticker"
        try await Task.sleep(for: .milliseconds(400))
        let seen = tab.pills(of: "ticker").first?.text
        #expect(seen != nil && seen != "tick 1")
        plugin.deactivate()
        try await Task.sleep(for: .milliseconds(200))
        #expect(tab.pills(of: "ticker").first?.text == seen)
    }

    @Test func folderLoadingAndTheStartingPlugins() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("swiftty-plugins-\(UUID().uuidString)")
        let dir = root.appendingPathComponent("installed"), carried = root.appendingPathComponent("carried")
        for folder in [dir, carried] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        defer { try? FileManager.default.removeItem(at: root) }
        func write(_ text: String, _ name: String, in folder: URL) throws { try Data(text.utf8).write(to: folder.appendingPathComponent(name)) }
        try write("swiftty.plugin({ id: 'one', name: 'Zed' })", "a.js", in: dir)
        try write("swiftty.plugin({ id: 'one' })", "b.js", in: dir)
        try write("nope(", "c.js", in: dir)
        try write(#"{"id": "old"}"#, "old.json", in: dir)
        try write("ignored", "notes.txt", in: dir)
        try write("swiftty.plugin({ id: 'first', order: 0 })", "first.js", in: dir)
        let loaded = PluginRegistry.load(from: dir)
        // Ordered by what each asks for, then by name; the rest is said.
        #expect(loaded.plugins.map(\.id) == ["first", "one"])
        #expect(Set(loaded.problems.keys) == ["b.js", "c.js", "old.json"])
        #expect(loaded.problems["old.json"]?.contains("JavaScript") == true)

        // The plugins the app carries are put into the folder once: a changed one stays as
        // it is, and a removed one stays removed.
        let suite = "swiftty-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try write("swiftty.plugin({ id: 'core' })", "core.js", in: carried)
        try write("swiftty.plugin({ id: 'one', name: 'carried' })", "a.js", in: carried)
        PluginRegistry.seed(from: carried, into: dir, defaults: defaults)
        #expect(PluginRegistry.load(from: dir).plugins.map(\.name) == ["first", "core", "Zed"])
        try FileManager.default.removeItem(at: dir.appendingPathComponent("core.js"))
        PluginRegistry.seed(from: carried, into: dir, defaults: defaults)
        #expect(PluginRegistry.load(from: dir).plugins.map(\.id) == ["first", "one"])
    }
}

struct HostTests {
    @Test func refusesDestinationsSSHWouldReadAsOptions() {
        #expect(SSH.isValidDestination("me@devbox"))
        #expect(SSH.isValidDestination("vps-dev"))
        #expect(!SSH.isValidDestination("-oProxyCommand=evil"))
        #expect(!SSH.isValidDestination("host; rm -rf"))
        #expect(!SSH.isValidDestination(""))
    }

    @Test func readsWhatAMachineSaysAboutItself() {
        let noise = "Welcome to the server\r\npassword: \r\n"
        let said = Data((noise + "\u{1b}]7337;swiftty-host;Linux;x86_64;2990240\u{07}").utf8)
        let machine = SSH.machine(in: said)
        #expect(machine == SSH.Machine(system: "Linux", machine: "x86_64", installed: "2990240"))
        // The backend there is this one when its checksum (or, without one, its size) is this file's.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("swiftty-backend-test-\(UUID().uuidString)")
        try? Data("abc".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let sum = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        #expect(SSH.Machine(system: "Linux", machine: "x86_64", installed: sum).has(file))
        #expect(SSH.Machine(system: "Linux", machine: "x86_64", installed: "3").has(file))
        #expect(!SSH.Machine(system: "Linux", machine: "x86_64", installed: String(sum.reversed())).has(file))
        #expect(!SSH.Machine(system: "Linux", machine: "x86_64", installed: "").has(file))
        #expect(machine?.platform == "linux-amd64")
        #expect(SSH.machine(in: Data(noise.utf8)) == nil)
        #expect(Backend.platform(system: "Linux", machine: "aarch64") == "linux-arm64")
        #expect(Backend.platform(system: "Darwin", machine: "arm64") == "darwin-arm64")
        #expect(Backend.platform(system: "FreeBSD", machine: "amd64") == nil)
        #expect(Backend.platform(system: "Linux", machine: "riscv64") == nil)
    }

    @Test func removingTheBackendLeavesWhatIsNotSwifttys() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("swiftty-remove-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = home.appendingPathComponent((SSH.backendPath as NSString).deletingLastPathComponent)
        let fm = FileManager.default
        func remove() -> String? { Subprocess.run("/bin/sh", ["-c", SSH.remoteCommand(SSH.removeScript)], environment: ["HOME": home.path, "PATH": "/usr/bin:/bin"]) }
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: home.appendingPathComponent(SSH.backendPath))
        try Data("x".utf8).write(to: folder.appendingPathComponent("swiftty-backend-1"))
        try Data("x".utf8).write(to: folder.appendingPathComponent("notes"))
        // Every version goes; a folder that holds something else stays, with it.
        #expect(remove() != nil)
        #expect(try fm.contentsOfDirectory(atPath: folder.path) == ["notes"])
        // With nothing else in it the folder goes too, and nothing there to remove is no failure.
        try fm.removeItem(at: folder.appendingPathComponent("notes"))
        #expect(remove() != nil && !fm.fileExists(atPath: folder.path))
        #expect(remove() != nil)
    }

    @Test func remoteCommandSurvivesTheLoginShell() throws {
        // What sshd does with it: hand the string to the login shell's -c.
        let script = "printf '%s|' \"it's\" 'a \"b\"' $((1+1)); printf done"
        let out = Subprocess.run("/bin/sh", ["-c", SSH.remoteCommand(script)])
        #expect(out == "it's|a \"b\"|2|done")
    }
}
