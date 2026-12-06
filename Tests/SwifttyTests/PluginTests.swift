import Foundation
import Testing
@testable import Swiftty

/// What the plugins' folder, repository and waiting do when things go wrong.
@MainActor @Suite struct PluginTests {
    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("swiftty-plugins-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @Test func aStartingPluginThatCouldNotBePutThereIsTriedAgain() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let carried = root.appendingPathComponent("carried"), folder = root.appendingPathComponent("installed")
        try FileManager.default.createDirectory(at: carried, withIntermediateDirectories: true)
        try Data("swiftty.plugin({ id: 'core' })".utf8).write(to: carried.appendingPathComponent("core.js"))
        let suite = "swiftty-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        // Something is in the way of the Plugins folder: the plugin is said, and not counted as put there.
        try Data().write(to: folder)
        let problems = PluginRegistry.seed(from: carried, into: folder, defaults: defaults)
        #expect(Array(problems.keys) == ["core.js"] && problems["core.js"]?.contains("couldn't be put into the Plugins folder") == true)
        #expect(defaults.stringArray(forKey: "seededPlugins") ?? [] == [])

        // Once it can be put there it is, and from then on it is the person's to keep or remove.
        try FileManager.default.removeItem(at: folder)
        #expect(PluginRegistry.seed(from: carried, into: folder, defaults: defaults).isEmpty)
        #expect(PluginRegistry.load(from: folder).plugins.map(\.id) == ["core"])
        #expect(defaults.stringArray(forKey: "seededPlugins") == ["core.js"])
        try FileManager.default.removeItem(at: folder.appendingPathComponent("core.js"))
        #expect(PluginRegistry.seed(from: carried, into: folder, defaults: defaults).isEmpty)
        #expect(PluginRegistry.load(from: folder).plugins.isEmpty)
    }

    @Test func aFolderThatIsNotThereHoldsNoPlugins() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let nowhere = PluginRegistry.load(from: root.appendingPathComponent("nothing"))
        #expect(nowhere.plugins.isEmpty && nowhere.problems.isEmpty)
        // One that can't be read is said.
        let file = root.appendingPathComponent("a-file")
        try Data().write(to: file)
        #expect(PluginRegistry.load(from: file).problems["a-file"]?.hasPrefix("the folder couldn't be read") == true)
        // Nothing is carried outside an app.
        let suite = "swiftty-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(PluginRegistry.seed(from: root.appendingPathComponent("nothing"), into: root, defaults: defaults).isEmpty)
    }

    /// A Plugins folder that isn't there, and that nothing here writes to.
    private var noFolder: URL { FileManager.default.temporaryDirectory.appendingPathComponent("swiftty-no-plugins-\(UUID().uuidString)") }

    private func entry(_ id: String = "npm", sha256: String?) -> PluginCatalog.Entry {
        .init(id: id, name: id, summary: "", symbol: nil, file: "plugins/\(id).js", sha256: sha256)
    }

    private func list(_ entries: [PluginCatalog.Entry]) -> Data {
        let plugins = entries.map { #"{"id":"\#($0.id)","name":"\#($0.name)","summary":"","file":"\#($0.file)","sha256":"\#($0.sha256 ?? "")"}"# }
        return Data(#"{"version":1,"plugins":[\#(plugins.joined(separator: ","))]}"#.utf8)
    }

    @Test func theCatalogRefusesAFileThatIsNotTheOneListed() throws {
        let data = Data("swiftty.plugin({ id: 'npm' })".utf8)
        let file = noFolder.appendingPathComponent("npm.js")
        let digest = PluginScript.digest(of: data)
        try PluginCatalog.check(data, is: entry(sha256: digest), at: file)
        try PluginCatalog.check(data, is: entry(sha256: digest.uppercased()), at: file)
        // A list without the file's SHA-256 has nothing to compare with.
        try PluginCatalog.check(data, is: entry(sha256: nil), at: file)
        // Another file than the one listed, however little it differs.
        let changed = #expect(throws: PluginScript.LoadError.self) {
            try PluginCatalog.check(data + Data("\n".utf8), is: entry(sha256: digest), at: file)
        }
        #expect(changed?.description.contains("SHA-256") == true)
        // The right file, but not the plugin that was asked for.
        let other = #expect(throws: PluginScript.LoadError.self) {
            try PluginCatalog.check(data, is: entry("yarn", sha256: digest), at: file)
        }
        #expect(other?.description.contains("different plugin") == true)
    }

    @Test func aListOlderThanTheRepositoryIsReadAgain() async throws {
        let data = Data("swiftty.plugin({ id: 'npm' })".utf8)
        let digest = PluginScript.digest(of: data), older = String(repeating: "0", count: 64)
        let current = list([entry(sha256: digest)]), stale = list([entry(sha256: older)]), without = list([])
        struct ReadAgain: Error {}

        // The file is the one listed: the list isn't read again.
        let agreeing = PluginCatalog(folder: noFolder) { path in
            if path == "index.json" { throw ReadAgain() }
            return data
        }
        #expect(try await agreeing.download(entry(sha256: digest)) == data)

        // The repository changed after the list was read: read again, the list names the file that is there now.
        let changed = PluginCatalog(folder: noFolder) { path in path == "index.json" ? current : data }
        #expect(try await changed.download(entry(sha256: older)) == data)
        #expect(changed.entries.map(\.sha256) == [digest])

        // The list and the file still don't agree: nothing is installed, and it says what to do.
        let disagreeing = PluginCatalog(folder: noFolder) { path in path == "index.json" ? stale : data }
        let refused = await #expect(throws: PluginScript.LoadError.self) { try await disagreeing.download(self.entry(sha256: older)) }
        #expect(refused?.description.contains("out of date") == true && refused?.description.contains("Try again") == true)

        // The plugin is gone from the repository's list.
        let gone = PluginCatalog(folder: noFolder) { path in path == "index.json" ? without : data }
        let unlisted = await #expect(throws: PluginScript.LoadError.self) { try await gone.download(self.entry(sha256: older)) }
        #expect(unlisted?.description.contains("doesn't list") == true)
    }

    @Test func anArgumentsSymbolGoesByWholeWords() {
        let none = "character.cursor.ibeam"
        #expect(ArgumentHint.icon(forName: "to") == "doc" && ArgumentHint.icon(forName: "from") == "doc")
        #expect(ArgumentHint.icon(forName: "repository") == none && ArgumentHint.icon(forName: "token") == none)
        #expect(ArgumentHint.icon(forName: "restart policy") == none && ArgumentHint.icon(forName: "format") == none)
        // Words stand apart whatever is between them, in any case.
        #expect(ArgumentHint.icon(forName: "New Name") == "tag" && ArgumentHint.icon(forName: "name:tag") == "tag")
        #expect(ArgumentHint.icon(forName: "host:container") == "network" && ArgumentHint.icon(forName: "user/repo") == "tag")
        #expect(ArgumentHint.icon(forName: "branch or file") == "doc" && ArgumentHint.icon(forName: "new branch") == "arrow.triangle.branch")
        // A word with an s at its end is the word.
        #expect(ArgumentHint.icon(forName: "files") == "doc" && ArgumentHint.icon(forName: "packages") == "shippingbox")
        #expect(ArgumentHint.icon(forName: "address") == "link" && ArgumentHint.icon(forName: "status") == none)
        // An assignment is one when it names nothing else.
        #expect(ArgumentHint.icon(forName: "NAME=value") == "tag" && ArgumentHint.icon(forName: "key=value") == "equal.circle")
        #expect(ArgumentHint("pattern", symbol: "magnifyingglass").icon == "magnifyingglass")
    }

    /// Tell a plugin of a prompt in a tab, wait until its handler has shown "started"
    /// there and is waited for, then cancel the waiting.
    private func cancelAtPrompt(_ plugin: PluginScript, _ tab: PluginTab) async {
        var waiting: Task<Void, Never>?
        await withCheckedContinuation { started in
            tab.onPills = { _ in started.resume() }
            waiting = Task { await plugin.dispatch(.prompt, to: tab) }
        }
        tab.onPills = nil
        waiting?.cancel()
        await waiting?.value
    }

    @Test func cancellingEndsTheWaitForAPromise() async throws {
        // A handler whose promise nothing ever settles.
        let plugin = try PluginScript(source: #"""
        swiftty.plugin({ id: "slow", activate() {
            swiftty.on("prompt", tab => { tab.setPills([{ text: "started" }]); return new Promise(() => {}); });
        } });
        """#)
        plugin.activate()
        let tab = PluginTab()
        // Cancelling ends the wait there and then, not when the promise has taken too long
        // (which would be said as the plugin's problem).
        await cancelAtPrompt(plugin, tab)
        #expect(plugin.problem == nil && tab.pills(of: "slow").map(\.text) == ["started"])
    }

    @Test func aPromiseRejectedAfterItsWaitEndedIsNotTheNextCallsProblem() async throws {
        // A handler whose promise is rejected later: when the plugin is asked for an argument's values.
        let plugin = try PluginScript(source: #"""
        var rejectLater = () => {};
        swiftty.plugin({ id: "late",
          activate() {
            swiftty.on("prompt", tab => {
              tab.setPills([{ text: "started" }]);
              return new Promise((_, reject) => { rejectLater = reject; });
            });
          },
          commands: [{ name: "tool", arguments: [() => { rejectLater(new Error("too late")); return Promise.resolve(["one", "two"]); }] }],
        });
        """#)
        plugin.activate()
        let tab = PluginTab()
        await cancelAtPrompt(plugin, tab)
        // The values are listed, and nothing is held against the plugin.
        let items = await CompletionEngine(specs: plugin.commands).completions(text: "tool ", caret: 5, shell: tab.snapshot, host: .local).items
        #expect(items.map(\.display) == ["one", "two"] && plugin.problem == nil)
    }
}
