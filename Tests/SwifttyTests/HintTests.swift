import Foundation
import Testing
@testable import Swiftty

@Suite struct HintTests {
    private let engine = CompletionEngine(specs: PluginRegistry.builtins.flatMap(\.commands))

    private func help(_ text: String) -> (signature: String, current: String?, summary: String?)? {
        guard let help = engine.argumentHelp(text: text, caret: (text as NSString).length) else { return nil }
        return (help.signature, help.placeholder, help.summary)
    }

    @Test func namesTheArgumentAtTheCaret() throws {
        let first = try #require(help("git clone "))
        #expect(first.signature == "git clone ‹url› [‹folder›]")
        #expect(first.current == "‹url›" && first.summary == "Where the repository is")
        // Typing an argument keeps its hint; finishing it moves to the next.
        #expect(help("git clone https://x")?.current == "‹url›")
        #expect(help("git clone https://x ")?.current == "[‹folder›]")
        // Past the last one nothing is current any more, unless the last repeats.
        #expect(help("git clone https://x there ")?.current == nil)
        #expect(help("git add a.txt b.txt ")?.current == "‹file›…")
        // Each slot knows what was typed into it.
        let slots = try #require(engine.argumentHelp(text: "git clone https://x there ", caret: 26)).slots
        #expect(slots.map(\.state) == [.filled, .filled] && slots.map(\.values) == [["https://x"], ["there"]])
        let adding = try #require(engine.argumentHelp(text: "git add a.txt b.txt ", caret: 20)).slots
        #expect(adding[0].state == .current && adding[0].values == ["a.txt", "b.txt"] && adding[0].symbol == "doc")
        #expect(slots[0].symbol == "link" && slots[1].symbol == "folder")
    }

    @Test func followsOptionsAndSubcommands() throws {
        // An option's value belongs to the option, and doesn't count as an argument.
        let message = try #require(help("git commit -m "))
        // The option's value is the current slot; the arguments wait after it.
        #expect(message.signature == "git commit -m ‹message› [‹file›…]" && message.summary == "Commit message")
        #expect(message.current == "‹message›")
        #expect(help("git switch -c topic ")?.current == "‹branch›")
        // Options given earlier are slots too, with their values.
        let given = try #require(engine.argumentHelp(text: "git commit --amend -m fix ", caret: 26)).slots
        #expect(given.prefix(2).map(\.option) == ["--amend", "-m"] && given.prefix(2).map(\.values) == [[], ["fix"]])
        #expect(given.prefix(2).allSatisfy { $0.state == .filled })
        // A finished option says what it does.
        #expect(help("git switch --create")?.summary == "Create and switch to a new branch")
        // Before a subcommand is chosen, that is what's expected.
        #expect(help("git ")?.current == "‹command›")
        #expect(help("git remote add origin ")?.current == "‹url›")
        // Wrappers and assignments in front don't confuse it.
        #expect(help("sudo LANG=C git merge ")?.current == "‹branch›")
        #expect(help("nosuchtool ") == nil)
        #expect(help("git status ") == nil)
    }

    @Test func jsonPluginsCanGiveHints() async throws {
        let plugin = try UserPlugin(json: Data(#"""
        { "id": "tool", "commands": [ { "name": "tool",
            "options": [ { "names": ["-o", "--output"], "summary": "Where to write", "hint": "file" } ],
            "arguments": [],
            "hints": [ "input", { "name": "extra", "summary": "More inputs", "optional": true, "repeats": true } ] } ] }
        """#.utf8))
        let engine = CompletionEngine(specs: plugin.commands)
        func current(_ text: String) -> String? { engine.argumentHelp(text: text, caret: (text as NSString).length)?.placeholder }
        #expect(current("tool ") == "‹input›")
        #expect(current("tool -o ") == "‹file›")
        #expect(current("tool -o out.txt in.txt ") == "[‹extra›…]")
        #expect(current("tool a b c ") == "[‹extra›…]")
        // The value of an option with only a hint completes to nothing, not to the command's arguments.
        let shell = ShellSnapshot(cwd: "/", home: nil, isLocal: true, lastExitCode: nil, values: [:])
        let items = await engine.completions(text: "tool -o ", caret: 8, shell: shell, host: .local).items
        #expect(items.isEmpty)
        // The example Swiftty writes for people has hints too.
        let npm = try UserPlugin(json: Data(UserPlugin.example.utf8))
        #expect(CompletionEngine(specs: npm.commands).argumentHelp(text: "npm run ", caret: 8)?.placeholder == "‹script›")
    }

    @Test func pillsCanShowTheTabsVariables() throws {
        let plugin = try UserPlugin(json: Data(#"""
        { "id": "aws", "pills": [ { "text": "{$AWS_PROFILE}", "help": "Profile {$AWS_PROFILE} in {$AWS_REGION}" },
                                   { "text": "debug", "when": "$DEBUG" } ] }
        """#.utf8))
        var shell = ShellSnapshot()
        #expect(plugin.pills(for: shell).isEmpty)
        shell.environment = ["AWS_PROFILE": "work", "AWS_REGION": "eu-central-1", "DEBUG": "1"]
        #expect(plugin.pills(for: shell).map(\.text) == ["work", "debug"])
        #expect(plugin.pills(for: shell).first?.help == "Profile work in eu-central-1")
    }

    @Test func catalogOnlyTakesPlainPluginFiles() {
        func entry(_ id: String, _ file: String) -> PluginCatalog.Entry { .init(id: id, name: id, summary: "", symbol: nil, file: file) }
        #expect(PluginCatalog.isSafe(entry("npm", "plugins/npm.json")))
        #expect(!PluginCatalog.isSafe(entry("npm", "../../npm.json")))
        #expect(!PluginCatalog.isSafe(entry("npm", "plugins/other.json")))
        #expect(!PluginCatalog.isSafe(entry("../x", "plugins/../x.json")))
        #expect(!PluginCatalog.isSafe(entry("", "plugins/.json")))
    }

    /// The plugins in the swiftty-plugins repository, when it is checked out next to this one.
    @Test func repositoryPluginsLoad() throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("swiftty-plugins/plugins")
        let files = ((try? FileManager.default.contentsOfDirectory(at: repo, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" }
        for file in files {
            let plugin = try UserPlugin(contentsOf: file)
            #expect(plugin.id == file.deletingPathExtension().lastPathComponent)
        }
        guard let docker = try files.first(where: { $0.lastPathComponent == "docker.json" }).map(UserPlugin.init(contentsOf:)) else { return }
        let engine = CompletionEngine(specs: docker.commands)
        #expect(engine.argumentHelp(text: "docker run -p ", caret: 14)?.placeholder == "‹host:container›")
        #expect(engine.argumentHelp(text: "docker compose up ", caret: 18)?.placeholder == "[‹service›…]")
    }
}
