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

private let host = ShellHost(id: "test", isLocal: true) { directory, prefix, _ in
    files[directory]?.filter { $0.name.lowercased().hasPrefix(prefix.lowercased()) }
}

private func shell(_ values: [String: String] = [:]) -> ShellSnapshot {
    var all = ["core.path": "/bin"]
    all.merge(values) { $1 }
    return ShellSnapshot(cwd: "/work", home: "/home/me", isLocal: true, lastExitCode: nil, values: all)
}

private func complete(_ text: String, _ values: [String: String] = [:]) async -> [Completion] {
    let engine = CompletionEngine(specs: PluginRegistry.builtins.flatMap(\.commands))
    return await engine.completions(text: text, caret: (text as NSString).length, shell: shell(values), host: host).items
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

@Suite struct CompletionEngineTests {
    @Test func commandNamesComeFromPath() async {
        let items = await complete("ls")
        #expect(items.map(\.display) == ["ls", "lsof"])   // "notes" isn't executable
        #expect(items.first?.replacement == "ls ")
    }

    @Test func pluginCommandsAreOffered() async {
        let items = await complete("con")
        #expect(items.contains { $0.display == "conda" && $0.detail != nil })
    }

    @Test func cdListsOnlyFolders() async {
        let items = await complete("cd ")
        #expect(items.map(\.display) == ["My Folder/", "src/"])
        #expect(items.first?.replacement == #"My\ Folder/"#)
    }

    @Test func pathsAfterAnEscapedFolder() async {
        let items = await complete(#"cat My\ Folder/"#)
        #expect(items.map(\.replacement) == [#"My\ Folder/a\ \(1\).txt "#])
    }

    @Test func pathsIgnoreCaseAndHideDotfiles() async {
        #expect(await complete("cat read").map(\.display) == ["readme.txt", "README.md"])
        #expect(await complete("cat .").map(\.display) == [".hidden"])
    }

    @Test func tildeUsesTheShellsHome() async {
        let items = await complete("cd ~/pro")
        #expect(items.map(\.replacement) == ["~/projects/"])
    }

    @Test func unknownCommandsCompleteFiles() async {
        #expect(await complete("frobnicate s").map(\.display) == ["src/"])
    }

    @Test func gitSubcommands() async {
        let items = await complete("git sw")
        #expect(items.map(\.display) == ["switch"])
        #expect(items.first?.kind == .subcommand)
    }

    @Test func gitBranches() async {
        let refs = "refs/heads/main\nrefs/heads/feature/login\nrefs/remotes/origin/HEAD\nrefs/remotes/origin/main"
        let state = ["git.head": "main", "git.refs": refs]
        #expect(await complete("git switch ", state).map(\.display) == ["main", "feature/login", "origin/main"])
        #expect(await complete("git switch log", state).map(\.display) == ["feature/login"])   // substring match
        #expect(await complete("git push ", state).map(\.display) == ["origin", "main", "feature/login"])
        #expect(await complete("git branch -d ", state).map(\.display) == ["main", "feature/login"])
        #expect(await complete("sudo git -C /tmp merge ma", state).map(\.display) == ["main", "origin/main"])
    }

    @Test func gitOptions() async {
        let items = await complete("git commit --a")
        #expect(items.map(\.display) == ["--all", "--amend"])
    }

    @Test func condaEnvironments() async {
        let state = ["conda.envs": "\n/opt/miniforge3\n/opt/miniforge3/envs/robot\n/Users/me/micromamba/envs/data\n"]
        #expect(await complete("conda activate ", state).map(\.display) == ["base", "robot", "data"])
        #expect(await complete("mamba install -n ro", state).map(\.display) == ["robot"])
        #expect(await complete("conda env remove --name d", state).map(\.display) == ["data"])
        #expect(await complete("conda deactivate ", state).isEmpty)
        #expect(await complete("conda act", state).map(\.display) == ["activate"])
    }
}

@Suite struct PillTests {
    @Test func gitAndCondaPills() {
        let plugins: [any SwifttyPlugin] = [CorePlugin(), GitPlugin(), CondaPlugin()]
        var s = shell(["git.head": "main", "conda.env": "robot"])
        s.cwd = "/home/me/projects"
        s.lastExitCode = 2
        let pills = plugins.flatMap { $0.pills(for: s) }
        #expect(pills.map(\.text) == ["~/projects", "exit 2", "main", "robot"])

        s.values = ["git.head": "detached:4ebafeb", "conda.env": "/opt/envs/thing"]
        s.lastExitCode = 0
        #expect(plugins.flatMap { $0.pills(for: s) }.map(\.text) == ["~/projects", "4ebafeb", "thing"])

        s.values = [:]
        #expect(plugins.flatMap { $0.pills(for: s) }.map(\.id) == ["core.cwd"])
    }

    @Test func probeKeysAreUniqueAndNamespaced() {
        var seen = Set<String>()
        for plugin in PluginRegistry.builtins {
            for probe in plugin.probes {
                #expect(probe.key.hasPrefix(plugin.id + "."))
                #expect(seen.insert(probe.key).inserted)
            }
        }
    }
}

@Suite struct ShellReportTests {
    static let probes = [
        ShellProbe("t.plain", "printf %s 'hello world'"),
        ShellProbe("t.lines", "printf 'a\\nb\\n'"),
        ShellProbe("t.empty", "true"),
        ShellProbe("t.fails", "echo oops >&2; return 3"),
        ShellProbe("t.shared", #"_x=1; printf %s "$PWD""#),
        ShellProbe("t.sees", #"printf %s "$_x""#),
    ]

    @Test(arguments: ["/bin/sh", "/bin/zsh", "/bin/bash"])
    func reportRoundTrips(shell: String) throws {
        let script = ShellReport.script(probes: Self.probes) + "printf before; _swiftty_report; printf after\n"
        let out = try #require(Subprocess.run(shell, ["-c", script], cwd: "/usr"))
        var scanner = ShellReportScanner()
        let result = scanner.feed(Data(out.utf8))
        #expect(String(decoding: result.passthrough, as: UTF8.self) == "beforeafter")
        #expect(result.reports == [[
            "t.plain": "hello world", "t.lines": "a\nb", "t.empty": "", "t.fails": "",
            "t.shared": "/usr", "t.sees": "1",
        ]])
    }

    @Test func scannerHandlesAnySplit() {
        let payload = Data("k\u{1f}v\u{1e}".utf8).base64EncodedString()
        let stream = Data("ab\u{1b}[31mred\u{1b}]7337;swiftty;\(payload)\u{07}cd\u{1b}]7;file:///x\u{07}\u{1b}".utf8)
        let plain = Data("ab\u{1b}[31mredcd\u{1b}]7;file:///x\u{07}\u{1b}".utf8)
        for cut in 0...stream.count {
            var scanner = ShellReportScanner()
            let a = scanner.feed(stream.prefix(cut))
            let b = scanner.feed(stream.dropFirst(cut))
            // A lone trailing ESC is held back until the next chunk decides what it starts.
            let c = scanner.feed(Data("x".utf8))
            #expect(a.passthrough + b.passthrough + c.passthrough == plain + Data("x".utf8), "cut at \(cut)")
            #expect(a.reports + b.reports == [["k": "v"]], "cut at \(cut)")
        }
    }

    @Test func realPluginsReportInARepository() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("swiftty-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        _ = Subprocess.run("/bin/sh", ["-c", "git init -q -b trunk && git -c user.name=t -c user.email=t@t commit -q --allow-empty -m x && git branch other"], cwd: dir.path)
        let probes = PluginRegistry.builtins.flatMap(\.probes)
        var values = await ShellReport.runLocally(probes: probes, cwd: dir.path)
        #expect(values["git.head"] == "trunk")
        #expect(values["git.refs"] == "refs/heads/other\nrefs/heads/trunk")
        #expect(values["core.home"] == NSHomeDirectory())

        _ = Subprocess.run("/bin/sh", ["-c", "git switch -q other"], cwd: dir.path)
        values = await ShellReport.runLocally(probes: probes, cwd: dir.path)
        #expect(values["git.head"] == "other")

        values = await ShellReport.runLocally(probes: probes, cwd: "/")
        #expect(values["git.head"] == "")
        #expect(values["git.refs"] == "")
    }

    @Test func historyFormats() {
        let zsh = Data(": 1700000000:0;git status\n: 1700000001:0;echo a\\\nb\nls\n".utf8)
        #expect(CommandHistory.parse(zsh) == ["git status", "echo a\nb", "ls"])
        let bash = Data("#1700000000\ngit status\n#1700000001\nls\n".utf8)
        #expect(CommandHistory.parse(bash) == ["git status", "ls"])
    }
}

@Suite struct UserPluginTests {
    @Test func exampleLoadsAndWorks() async throws {
        let plugin = try UserPlugin(json: Data(UserPlugin.example.utf8))
        #expect(plugin.id == "npm")
        #expect(plugin.probes.map(\.key) == ["npm.name", "npm.scripts"])

        // Its probes really work, in a folder with a package.json.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("swiftty-npm-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data(#"{\#n  "name": "my-app",\#n  "scripts": {\#n    "build": "tsc",\#n    "test": "jest"\#n  }\#n}\#n"#.utf8)
            .write(to: dir.appendingPathComponent("package.json"))
        let values = await ShellReport.runLocally(probes: plugin.probes, cwd: dir.path)
        #expect(values["npm.name"] == "my-app")
        #expect(values["npm.scripts"] == "build\ntest")

        let shell = ShellSnapshot(cwd: dir.path, home: nil, isLocal: true, lastExitCode: nil, values: values)
        #expect(plugin.pills(for: shell).map(\.text) == ["my-app"])
        #expect(plugin.pills(for: ShellSnapshot()).isEmpty)

        let engine = CompletionEngine(specs: plugin.commands)
        func complete(_ text: String) async -> [String] {
            await engine.completions(text: text, caret: (text as NSString).length, shell: shell, host: .local).items.map(\.display)
        }
        #expect(await complete("npm run ") == ["build", "test"])
        #expect(await complete("npm i") == ["install", "init"])
        #expect(await complete("npm install -") == ["-D", "--save-dev"])
    }

    @Test func mistakesAreExplained() {
        func problem(_ json: String) -> String {
            do { _ = try UserPlugin(json: Data(json.utf8)); return "" } catch { return String(describing: error) }
        }
        #expect(problem(#"{"name": "x"}"#).contains("missing \"id\""))
        #expect(problem(#"{"id": "Bad Id"}"#).contains("lowercase"))
        #expect(problem(#"{"id": "x", "commands": [{"name": "x", "arguments": ["nope"]}]}"#).contains("unknown argument source"))
        #expect(problem("{").contains("not valid JSON"))
    }

    @Test func folderLoadingSkipsBrokenAndDuplicateFiles() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("swiftty-plugins-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data(#"{"id": "one", "pills": [{"text": "hi"}]}"#.utf8).write(to: dir.appendingPathComponent("a.json"))
        try Data(#"{"id": "git"}"#.utf8).write(to: dir.appendingPathComponent("b.json"))
        try Data("nope".utf8).write(to: dir.appendingPathComponent("c.json"))
        try Data("ignored".utf8).write(to: dir.appendingPathComponent("notes.txt"))
        let loaded = UserPlugin.loadAll(from: dir, reserved: ["git"])
        #expect(loaded.plugins.map(\.id) == ["one"])
        #expect(Set(loaded.problems.keys) == ["b.json", "c.json"])
        #expect(loaded.plugins[0].pills(for: ShellSnapshot()).map(\.text) == ["hi"])
    }
}

extension ShellReport {
    /// Runs the probes as a shell would before a prompt, and reads back what they report.
    static func runLocally(probes: [ShellProbe], cwd: String) async -> [String: String] {
        let script = script(probes: probes) + "_swiftty_report\n"
        let path = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
        guard let out = Subprocess.run("/bin/sh", ["-c", script], cwd: cwd,
                                       environment: ["PATH": path, "HOME": NSHomeDirectory()]) else { return [:] }
        var scanner = ShellReportScanner()
        return scanner.feed(Data(out.utf8)).reports.last ?? [:]
    }
}

@MainActor
struct ShellProcessTests {
    /// Collects what a process prints until it ends.
    private func run(_ script: String, input: String? = nil) async throws -> (output: String, code: Int32) {
        var output = Data()
        var process: ShellProcess?
        let code: Int32 = try await withCheckedThrowingContinuation { done in
            do {
                process = try ShellProcess(
                    .init(executable: "/bin/sh", arguments: ["-c", script], environment: ["PATH": "/usr/bin:/bin", "TERM": "dumb"], cwd: "/"),
                    columns: 91, rows: 17, cellWidth: 8, cellHeight: 16,
                    onOutput: { output.append($0) }, onExit: { done.resume(returning: $0) })
                if let input { process?.write(Data(input.utf8)) }
            } catch {
                done.resume(throwing: error)
            }
        }
        _ = process
        return (String(decoding: output, as: UTF8.self), code)
    }

    @Test func runsOnATerminalOfTheGivenSize() async throws {
        let r = try await run("test -t 0 && stty size; pwd; exit 7")
        #expect(r.output.replacingOccurrences(of: "\r\n", with: "\n") == "17 91\n/\n")
        #expect(r.code == 7)
    }

    @Test func passesInputAndDeliversEverythingBeforeTheExitCode() async throws {
        // Much more than one read, right before exiting: nothing may be lost.
        let r = try await run("read line; echo \"got $line\"; seq 1 20000; exit 0", input: "hello\n")
        #expect(r.output.contains("got hello"))
        #expect(r.output.hasSuffix("20000\r\n"))
        #expect(r.code == 0)
    }

    @Test func reportsTheSignalThatEndedIt() async throws {
        let r = try await run("kill -TERM $$")
        #expect(r.code == 128 + SIGTERM)
    }
}

struct HostTests {
    @Test func remoteCommandSurvivesTheLoginShell() throws {
        // What sshd does with it: hand the string to the login shell's -c.
        let script = "printf '%s|' \"it's\" 'a \"b\"' $((1+1)); printf done"
        let out = Subprocess.run("/bin/sh", ["-c", SSH.remoteCommand(script)])
        #expect(out == "it's|a \"b\"|2|done")
    }

    @Test func refusesDestinationsSSHWouldReadAsOptions() {
        #expect(SSH.isValidDestination("me@devbox"))
        #expect(SSH.isValidDestination("vps-dev"))
        #expect(!SSH.isValidDestination("-oProxyCommand=evil"))
        #expect(!SSH.isValidDestination("host; rm -rf"))
        #expect(!SSH.isValidDestination(""))
    }
}
