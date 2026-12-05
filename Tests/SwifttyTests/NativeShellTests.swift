import Foundation
import Testing
@testable import Swiftty

@Suite struct NativeShellTests {
    /// A folder with a few files and a program, and a shell standing in it.
    private func fixture() throws -> (state: ShellContext, folder: String) {
        let folder = (NSTemporaryDirectory() as NSString).appendingPathComponent("swiftty-shell-\(UUID().uuidString)")
        let fm = FileManager.default
        try fm.createDirectory(atPath: folder + "/sub dir", withIntermediateDirectories: true)
        for name in ["a.log", "b.log", "notes.txt", ".hidden.log"] { fm.createFile(atPath: folder + "/" + name, contents: nil) }
        fm.createFile(atPath: folder + "/tool", contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755])
        let real = (folder as NSString).resolvingSymlinksInPath
        var state = ShellContext(cwd: real, environment: ["PATH": "/bin:/usr/bin", "HOME": "/home/me", "NAME": "two words"])
        state.aliases = ["ll": "ls -l", "both": "ls | wc"]
        state.functions = ["conda"]
        state.lastExitCode = 3
        return (state, real)
    }

    private func words(_ text: String, _ state: ShellContext) -> [String]? {
        guard case .words(let words, _) = NativeShell.tokenize(text, state: state) else { return nil }
        return words.map(\.text)
    }

    @Test func splitsQuotesAndVariables() throws {
        let (state, folder) = try fixture()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        #expect(words(#"echo "a b" 'c $NAME' d\ e"#, state) == ["echo", "a b", "c $NAME", "d e"])
        // Like zsh: a variable stays one word, whatever is in it.
        #expect(words(#"echo $NAME "${NAME}!" $? $MISSING. ~ ~/x a~"#, state)
                == ["echo", "two words", "two words!", "3", ".", "/home/me", "/home/me/x", "a~"])
        #expect(words("echo $ 5$", state) == ["echo", "$", "5$"])
    }

    @Test func runsProgramsFromThePath() throws {
        let (state, folder) = try fixture()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        #expect(NativeShell.plan("ls -l 'sub dir'", state: state).action
                == .run(path: "/bin/ls", arguments: ["-l", "sub dir"], environment: state.environment))
        var withVariable = state.environment
        withVariable["LANG"] = "C"
        #expect(NativeShell.plan("LANG=C ls", state: state).action == .run(path: "/bin/ls", arguments: [], environment: withVariable))
        #expect(NativeShell.plan("./tool x", state: state).action
                == .run(path: folder + "/tool", arguments: ["x"], environment: state.environment))
        #expect(NativeShell.plan("FOO=1 BAR='2 3'", state: state).action == .assign(["FOO": "1", "BAR": "2 3"]))
        #expect(NativeShell.plan("   ", state: state).action == .empty)
    }

    @Test func matchesFileNames() throws {
        let (state, folder) = try fixture()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let plan = NativeShell.plan("ls *.log '*.log' nothing*", state: state)
        #expect(plan.action == .run(path: "/bin/ls", arguments: ["a.log", "b.log", "*.log", "nothing*"], environment: state.environment))
        #expect(plan.globbed == 2)
    }

    @Test func knowsWhatItCannotRun() throws {
        let (state, folder) = try fixture()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        func action(_ text: String) -> NativeShell.Action { NativeShell.plan(text, state: state).action }
        #expect(action("ls | wc") == .zsh(reason: "a pipe"))
        #expect(action("ls > out") == .zsh(reason: "redirection"))
        #expect(action("make && make test") == .zsh(reason: "several commands"))
        #expect(action("echo $(date)") == .zsh(reason: "command substitution"))
        #expect(action("echo 'a | b' \"c > d\"") == .run(path: "/bin/echo", arguments: ["a | b", "c > d"], environment: state.environment))
        #expect(action("conda activate base") == .zsh(reason: "a zsh function"))
        #expect(action("source x.sh") == .zsh(reason: "a zsh command"))
        #expect(action("both") == .zsh(reason: "an alias that needs zsh"))
        #expect(action("echo 'open") == .incomplete("Missing closing '"))
        #expect(action("nosuchprogram x") == .notFound(name: "nosuchprogram", message: "No program called nosuchprogram"))
        #expect(action("./notes.txt") == .notFound(name: "./notes.txt", message: "Not a program (no permission to run it)"))
    }

    @Test func aliasesAndBuiltins() throws {
        let (state, folder) = try fixture()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let plan = NativeShell.plan("ll *.txt", state: state)
        #expect(plan.action == .run(path: "/bin/ls", arguments: ["-l", "notes.txt"], environment: state.environment))
        #expect(plan.alias == "ls -l")
        // Quoting the name asks for the program itself.
        #expect(NativeShell.plan("'ll'", state: state).action == .notFound(name: "ll", message: "No program called ll"))
        #expect(NativeShell.plan("cd 'sub dir'", state: state).action == .builtin(name: "cd", arguments: ["sub dir"]))
        // A folder by itself means "go there".
        #expect(NativeShell.plan("./sub\\ dir", state: state).action == .builtin(name: "cd", arguments: ["./sub dir"]))
        #expect(NativeShell.plan("export A=1 B=$NAME", state: state).action == .builtin(name: "export", arguments: ["A=1", "B=two words"]))
    }

    @Test func colorsTheTypedText() throws {
        let (state, folder) = try fixture()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let spans = NativeShell.plan("ls -l \"é $NAME\" | wc", state: state).spans
        #expect(spans.contains(.init(range: NSRange(location: 6, length: 9), kind: .string)))
        #expect(spans.contains(.init(range: NSRange(location: 9, length: 5), kind: .variable)))
        #expect(spans.contains(.init(range: NSRange(location: 16, length: 1), kind: .shellSyntax)))
    }

    @Test func zshHandsItsStateBack() throws {
        let folder = (NSTemporaryDirectory() as NSString).appendingPathComponent("swiftty-zsh-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: folder) }
        Zsh.prepare(stateFolder: folder)
        // No startup files: only what the line itself does.
        let launch = Zsh.launch("cd /usr && export SWIFT_TEST='a b' && alias hi='echo hi' && greet() { :; }; false",
                                stateFolder: folder,
                                environment: ["PATH": "/a:/usr/bin:/bin:/a", "HOME": "/var/empty", "ZDOTDIR": "/var/empty", "GIVEN": "1"],
                                cwd: "/")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: launch.executable)
        p.arguments = launch.arguments
        p.environment = launch.environment
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        #expect(p.terminationStatus == 1)
        let snapshot = try #require(Zsh.read(stateFolder: folder))
        #expect(snapshot.cwd == "/usr")
        #expect(snapshot.environment["SWIFT_TEST"] == "a b")
        #expect(snapshot.environment["GIVEN"] == "1")
        #expect(snapshot.environment["PATH"] == "/a:/usr/bin:/bin")
        #expect(snapshot.environment["SWIFTTY_COMMAND"] == nil && snapshot.environment["PWD"] == nil)
        #expect(snapshot.aliases["hi"] == "echo hi")
        #expect(snapshot.functions.contains("greet"))
    }
}
