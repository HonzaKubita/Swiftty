import Foundation
import Testing
@testable import Swiftty

/// Talks to a real swiftty-backend (built by scripts/build-backend.sh).
@MainActor
struct BackendTests {
    /// Collects what a backend says, and lets a test wait for something in it.
    @MainActor
    final class Listener {
        var messages: [BackendMessage] = []
        var output = Data()
        var closed = false
        /// What came with `closed`.
        var said: String?
        private var waiters: [(check: () -> Bool, done: CheckedContinuation<Void, Never>)] = []

        func heard(_ event: BackendConnection.Event) {
            switch event {
            case .message(let message): messages.append(message)
            case .output(let data): output.append(data)
            case .closed(let said):
                closed = true
                self.said = said
            }
            let ready = waiters.filter { $0.check() }
            waiters.removeAll { $0.check() }
            ready.forEach { $0.done.resume() }
        }

        func wait(for check: @escaping () -> Bool) async {
            if check() { return }
            await withCheckedContinuation { waiters.append((check, $0)) }
        }
    }

    /// A backend with a home folder of its own, so the tests don't see the real startup file.
    /// - Parameter startupFile: what its ~/.swifttyrc holds; nil for none.
    private func start(cwd: String, startupFile: String? = nil, extra: [String: String] = [:], local: Bool? = nil) throws -> (BackendConnection, Listener, home: URL) {
        let binary = try #require(Backend.binary(for: Backend.localPlatform), "run scripts/build-backend.sh first")
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("swiftty-home-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try startupFile.map { try Data($0.utf8).write(to: home.appendingPathComponent(".swifttyrc")) }
        let environment = ["HOME": home.path, "PATH": "/usr/bin:/bin", "USER": NSUserName()].merging(extra) { $1 }
        let listener = Listener()
        let connection = BackendConnection(on: try BackendLink(executable: binary.path, environment: environment)) { listener.heard($0) }
        connection.send(BackendRequest(op: "init", cwd: cwd, local: local))
        return (connection, listener, home)
    }

    private func sh(_ script: String) -> BackendRequest { BackendRequest(op: "capture", argv: ["sh", "-c", script]) }

    @Test func runsACommandAndKeepsItsState() async throws {
        let (backend, listener, home) = try start(cwd: "/usr")
        await listener.wait { listener.messages.contains { $0.ev == "ready" } }
        #expect(listener.messages.last { $0.ev == "state" }?.cwd == "/usr")

        // A plan says which program will run, and where the others with its name are.
        let plan = try #require(await backend.ask(BackendRequest(op: "plan", text: "ls -l | wc"))?.plan)
        #expect(plan.action == "shell" && plan.message == "a pipe")
        let ls = try #require(await backend.ask(BackendRequest(op: "plan", text: "ls -l"))?.plan)
        #expect(ls.action == "run" && ls.path == "/bin/ls" && ls.spans.first == .init(loc: 0, len: 2, kind: "command"))

        // The reply comes before the output, and the output before the exit.
        var nothingPrintedYet = false
        let started: BackendMessage? = await withCheckedContinuation { answered in
            backend.request(BackendRequest(op: "run", text: "echo one $HOME/x", cols: 80, rows: 24)) {
                nothingPrintedYet = listener.output.isEmpty
                answered.resume(returning: $0)
            }
        }
        #expect(started?.result == "started" && nothingPrintedYet)
        await listener.wait { listener.messages.contains { $0.ev == "exit" } }
        #expect(String(decoding: listener.output, as: UTF8.self) == "one \(home.path)/x\r\n")
        #expect(listener.messages.last?.code == 0)

        // cd is the backend's own; a line for the real shell hands its state back.
        let moved = await backend.ask(BackendRequest(op: "run", text: "cd bin"))
        #expect(moved?.result == "note" && moved?.note?.kind == "folder")
        listener.messages.removeAll()
        let viaShell = await backend.ask(BackendRequest(op: "run", text: "cd .. && export KEPT_T=7; exit 3", cols: 80, rows: 24))
        #expect(viaShell?.viaShell == true)
        await listener.wait { listener.messages.contains { $0.ev == "exit" } }
        #expect(listener.messages.last?.code == 3)
        let entries = try #require(await backend.ask(BackendRequest(op: "list", dir: "/usr", prefix: "bi", limit: 10))?.entries)
        #expect(entries.map(\.n) == ["bin"] && entries[0].d)
        // A line that ends in `exit` hands its folder and variables back like any other.
        #expect(await backend.ask(sh("printf %s \"$PWD $KEPT_T\""))?.out == "/usr 7")

        // What plugins ask: a program's output and how it ended, a file's text.
        let asked = await backend.ask(BackendRequest(op: "capture", argv: ["ls", "-d", "bin", "nothing-here"], dir: "/usr"))
        #expect(asked?.out == "bin\n" && asked?.code != 0)
        #expect(await backend.ask(BackendRequest(op: "capture", argv: ["nosuchprogram"]))?.code == 127)
        #expect(await backend.ask(BackendRequest(op: "capture", argv: ["pwd"], dir: ".."))?.out == "/\n")
        #expect(await backend.ask(BackendRequest(op: "read", path: "/etc/shells"))?.out?.contains("/bin/sh") == true)
        #expect(await backend.ask(BackendRequest(op: "read", path: "nothing-here")).map { $0.out == nil } == true)

        backend.close()
        await listener.wait { listener.closed }
    }

    @Test func aTabStartsFromTheStartupFileAndNoShell() async throws {
        let (backend, listener, home) = try start(cwd: "/", startupFile: """
            # mine
            export PATH=~/tools:$PATH EDITOR=vi
            alias here='pwd'
            ls | wc
            """)
        await listener.wait { listener.messages.contains { $0.ev == "ready" } }
        let state = try #require(listener.messages.first { $0.ev == "state" })
        // The machine's own folders (/etc/paths) come first, the file adds to them.
        #expect(state.env?["PATH"]?.hasPrefix(home.path + "/tools:/usr/local/bin:") == true)
        #expect(state.env?["EDITOR"] == "vi" && state.env?["TERM"] == "xterm-256color")
        // A line it can't use is said, not passed over.
        await listener.wait { listener.messages.contains { $0.ev == "note" } }
        #expect(listener.messages.first { $0.ev == "note" }?.note?.text.hasPrefix(".swifttyrc line 4:") == true)
        // The alias works by itself and inside a line for a real shell (which reads no startup file of its own).
        try Data("export FROM_ZSHRC=1\n".utf8).write(to: home.appendingPathComponent(".zshenv"))
        #expect(await backend.ask(BackendRequest(op: "plan", text: "here"))?.plan?.alias == "pwd")
        _ = await backend.ask(BackendRequest(op: "run", text: "here | cat; echo $FROM_ZSHRC.", cols: 80, rows: 24))
        await listener.wait { listener.messages.contains { $0.ev == "exit" } }
        #expect(String(decoding: listener.output, as: UTF8.self) == "/\r\n.\r\n")

        // The file can be read and saved from the app; saving starts the tab over from it.
        let file = await backend.ask(BackendRequest(op: "rc"))
        #expect(file?.path == home.path + "/.swifttyrc" && file?.out?.hasPrefix("# mine") == true)
        let saved = await backend.ask(BackendRequest(op: "writerc", text: "export EDITOR=nano\n"))
        #expect(saved?.result == "written" && saved?.note == nil)
        #expect(listener.messages.last { $0.ev == "state" }?.env?["EDITOR"] == "nano")
        #expect(await backend.ask(BackendRequest(op: "plan", text: "here"))?.plan?.action == "notFound")
        backend.close()
    }

    @Test func aShellsSetupCanBeBroughtOver() async throws {
        let (backend, listener, home) = try start(cwd: "/", extra: ["SHELL": "/bin/zsh"])
        try Data("export PATH=$HOME/bin:$PATH\nexport MY_EDITOR='nano -w'\nalias gs='git status'\ngreet() { echo hi; }\n".utf8)
            .write(to: home.appendingPathComponent(".zshrc"))
        await listener.wait { listener.messages.contains { $0.ev == "ready" } }
        // Without a startup file nothing of zsh's is known.
        #expect(listener.messages.first { $0.ev == "state" }?.env?["MY_EDITOR"] == nil)
        let none = await backend.ask(BackendRequest(op: "rc"))
        #expect(none?.out == nil && none?.shell == "zsh")

        let found = try #require(await backend.ask(BackendRequest(op: "import")))
        let text = try #require(found.out)
        #expect(found.shell == "zsh")
        #expect(text.contains("export PATH=~/bin:$PATH\n") && text.contains("export MY_EDITOR='nano -w'\n"))
        #expect(text.contains("alias gs='git status'\n") && !text.contains("greet") && !text.contains("run-help"))
        // Nothing was written by looking.
        #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent(".swifttyrc").path))
        #expect(await backend.ask(BackendRequest(op: "writerc", text: text))?.result == "written")
        let state = listener.messages.last { $0.ev == "state" }
        #expect(state?.env?["MY_EDITOR"] == "nano -w" && state?.env?["PATH"]?.hasPrefix(home.path + "/bin:") == true)
        backend.close()
    }

    @Test func filesOpenInTheEditorAndTheViewer() async throws {
        let (backend, listener, home) = try start(cwd: "/")
        await listener.wait { listener.messages.contains { $0.ev == "ready" } }
        try Data("# Title\n".utf8).write(to: home.appendingPathComponent("notes.md"))
        try Data([0xff, 0x00, 0x01]).write(to: home.appendingPathComponent("picture"))
        func run(_ line: String) async -> BackendMessage? { await backend.ask(BackendRequest(op: "run", text: line, cols: 80, rows: 24)) }
        // Both are Swiftty's own commands and hand the app the file's place and text.
        #expect(await backend.ask(BackendRequest(op: "plan", text: "edit ~/notes.md"))?.plan?.action == "builtin")
        let shown = await run("view ~/notes.md")
        #expect(shown?.result == "view" && shown?.path == home.path + "/notes.md" && shown?.out == "# Title\n" && shown?.size == 8)
        // The viewer takes what isn't text too, and fetches its bytes piece by piece.
        let picture = await run("view ~/picture")
        #expect(picture?.result == "view" && picture?.out == nil && picture?.size == 3)
        let piece = await backend.ask(BackendRequest(op: "bytes", limit: 2, path: home.path + "/picture", offset: 1))
        #expect(piece?.bytes == Data([0x00, 0x01]))
        #expect(await backend.ask(BackendRequest(op: "bytes", path: home.path + "/picture", offset: 3))?.bytes?.isEmpty == true)
        #expect(await backend.ask(BackendRequest(op: "bytes", path: home.path + "/nothing"))?.result == "refused")
        let opened = await run("edit ~/notes.md")
        #expect(opened?.result == "edit" && opened?.out == "# Title\n")
        // A file that isn't there opens empty in the editor, and is made by saving.
        let new = await run("edit ~/new.txt")
        #expect(new?.result == "edit" && new?.path == home.path + "/new.txt" && new?.out == nil)
        #expect(!FileManager.default.fileExists(atPath: home.path + "/new.txt"))
        #expect(await backend.ask(BackendRequest(op: "write", text: "hello\n", path: home.path + "/new.txt"))?.result == "written")
        #expect(try String(contentsOfFile: home.path + "/new.txt", encoding: .utf8) == "hello\n")
        // What can't be opened is said.
        #expect(await run("view ~/nothing.md")?.note?.text == "No file at ~/nothing.md")
        #expect(await run("edit ~")?.note?.text == "~ is a folder")
        #expect(await run("edit ~/picture")?.note?.text == "~/picture isn't a text file")
        #expect(await run("edit ~/no/such/folder/x")?.note?.text == "No folder at ~/no/such/folder")
        #expect(await run("edit")?.note?.error == true && listener.messages.last { $0.ev == "state" }?.lastExit == 1)
        // Option-Tab moves from Swiftty's own command to a program of the same name.
        try Data("#!/bin/sh\necho the program\n".utf8).write(to: home.appendingPathComponent("view"))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: home.path + "/view")
        _ = await run("export PATH=$HOME:$PATH")
        let first = await backend.ask(BackendRequest(op: "plan", text: "view x"))?.plan
        #expect(first?.action == "builtin" && first?.choices?.prefix(2) == ["builtin", home.path + "/view"])
        let second = await backend.ask(BackendRequest(op: "cycle", text: "view x"))?.plan
        #expect(second?.action == "run" && second?.path == home.path + "/view" && second?.choice == 1)
        backend.close()
    }

    @Test func exitCanAskForTheBackendToBeRemovedFromAServer() async throws {
        func run(_ line: String, on backend: BackendConnection) async -> BackendMessage? { await backend.ask(BackendRequest(op: "run", text: line, cols: 80, rows: 24)) }
        // On a server's tab the app is told to remove the backend as it closes the tab.
        let (server, heard, _) = try start(cwd: "/")
        await heard.wait { heard.messages.contains { $0.ev == "ready" } }
        #expect(await server.ask(BackendRequest(op: "plan", text: "exit --remove-backend"))?.plan?.message == "Close the tab and remove Swiftty's backend from this machine")
        #expect(await run("exit --remove", on: server)?.note?.error == true)
        let plain = await run("exit", on: server)
        #expect(plain?.result == "exit" && plain?.removeBackend != true)
        let removing = await run("exit --remove-backend", on: server)
        #expect(removing?.result == "exit" && removing?.removeBackend == true)
        server.close()

        // On the app's machine the backend is the app's own: the tab stays, and says so.
        let (backend, listener, _) = try start(cwd: "/", local: true)
        await listener.wait { listener.messages.contains { $0.ev == "ready" } }
        let refused = await run("exit --remove-backend", on: backend)
        #expect(refused?.result == "note" && refused?.note?.error == true)
        #expect(await run("exit", on: backend)?.result == "exit")
        backend.close()
    }

    @Test func sshToAHostIsSwifttysOwnOnTheAppsMachine() async throws {
        let (backend, listener, _) = try start(cwd: "/", local: true)
        await listener.wait { listener.messages.contains { $0.ev == "ready" } }
        func plan(_ line: String) async -> ShellPlan? { await backend.ask(BackendRequest(op: "plan", text: line))?.plan }
        func run(_ line: String) async -> BackendMessage? { await backend.ask(BackendRequest(op: "run", text: line, cols: 80, rows: 24)) }
        // A line that only names a host: the app is asked to connect, and nothing runs.
        #expect(await plan("ssh me@devbox")?.action == "builtin")
        let asked = await run("ssh -p 2222 me@devbox")
        #expect(asked?.result == "connect" && asked?.path == "me@devbox:2222")
        // Anything more is the ssh program's.
        let program = await plan("ssh me@devbox uptime")
        #expect(program?.action == "run" && program?.path == "/usr/bin/ssh")
        backend.close()

        // On a server's tab, ssh is always the program: the server is where it connects from.
        let (server, heard, _) = try start(cwd: "/")
        await heard.wait { heard.messages.contains { $0.ev == "ready" } }
        #expect(await server.ask(BackendRequest(op: "plan", text: "ssh me@devbox"))?.plan?.action == "run")
        server.close()
    }

    @Test func theFileBrowsersRequests() async throws {
        let (backend, listener, home) = try start(cwd: "/")
        await listener.wait { listener.messages.contains { $0.ev == "ready" } }
        try FileManager.default.createDirectory(at: home.appendingPathComponent("docs/deep"), withIntermediateDirectories: true)
        try Data("# hi\n".utf8).write(to: home.appendingPathComponent("docs/a.md"))
        func run(_ line: String) async -> BackendMessage? { await backend.ask(BackendRequest(op: "run", text: line, cols: 80, rows: 24)) }
        func cwd() -> String? { listener.messages.last { $0.ev == "state" }?.cwd }
        // browse opens on the tab's folder, or goes to the one named first.
        let here = await run("browse")
        #expect(here?.result == "browse" && here?.path == "/")
        let there = await run("browse ~/docs")
        #expect(there?.result == "browse" && there?.path == home.path + "/docs" && cwd() == home.path + "/docs")
        #expect(await run("browse ~/nothing")?.note?.text == "No folder at ~/nothing")
        #expect(await run("browse a b")?.note?.error == true)
        // Clicking through: the tab's folder follows, with no command and its last result kept.
        _ = await run("false")
        await listener.wait { listener.messages.contains { $0.ev == "exit" } }
        let moved = await backend.ask(BackendRequest(op: "cd", path: home.path + "/docs/deep"))
        #expect(moved?.note?.error == false && cwd() == home.path + "/docs/deep")
        #expect(await backend.ask(BackendRequest(op: "cd", path: home.path + "/docs/a.md"))?.note?.error == true)
        #expect(cwd() == home.path + "/docs/deep")
        // A file is handed over as view would hand it.
        let file = await backend.ask(BackendRequest(op: "open", path: home.path + "/docs/a.md"))
        #expect(file?.result == "view" && file?.out == "# hi\n" && file?.size == 5)
        #expect(await backend.ask(BackendRequest(op: "open", path: home.path + "/docs/none"))?.note?.error == true)
        #expect(listener.messages.last { $0.ev == "state" }?.lastExit == 1)
        backend.close()
    }

    @Test func aScriptMustSayWhatRunsIt() async throws {
        let (backend, listener, home) = try start(cwd: "/")
        await listener.wait { listener.messages.contains { $0.ev == "ready" } }
        let bare = home.appendingPathComponent("bare"), proper = home.appendingPathComponent("proper")
        try Data("echo from a script\n".utf8).write(to: bare)
        try Data("#!/bin/sh\necho from a script\n".utf8).write(to: proper)
        for file in [bare, proper] { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path) }
        // No "#!" line: Swiftty doesn't pick a shell for it.
        let refused = await backend.ask(BackendRequest(op: "run", text: bare.path, cols: 80, rows: 24))
        #expect(refused?.result == "note" && refused?.note?.error == true)
        #expect(refused?.note?.text.contains("doesn't say what runs it") == true)
        let started = await backend.ask(BackendRequest(op: "run", text: proper.path, cols: 80, rows: 24))
        #expect(started?.result == "started")
        await listener.wait { listener.messages.contains { $0.ev == "exit" } }
        #expect(String(decoding: listener.output, as: UTF8.self) == "from a script\r\n")
        backend.close()
    }

    @Test func tabsOnOneBackendKeepToThemselves() async throws {
        let binary = try #require(Backend.binary(for: Backend.localPlatform), "run scripts/build-backend.sh first")
        let link = try BackendLink(executable: binary.path, environment: ["HOME": "/var/empty", "PATH": "/usr/bin:/bin"])
        let heardOne = Listener(), heardTwo = Listener()
        let one = BackendConnection(on: link) { heardOne.heard($0) }
        let two = BackendConnection(on: link) { heardTwo.heard($0) }
        one.send(BackendRequest(op: "init", cwd: "/usr"))
        two.send(BackendRequest(op: "init", cwd: "/usr/bin"))
        await heardOne.wait { heardOne.messages.contains { $0.ev == "ready" } }
        await heardTwo.wait { heardTwo.messages.contains { $0.ev == "ready" } }

        // Each has its own folder, variables and running program.
        _ = await one.ask(BackendRequest(op: "run", text: "export SWIFTTY_T=one"))
        _ = await one.ask(BackendRequest(op: "run", text: "cat", cols: 80, rows: 24))
        _ = await two.ask(BackendRequest(op: "run", text: "echo $SWIFTTY_T.", cols: 80, rows: 24))
        await heardTwo.wait { heardTwo.messages.contains { $0.ev == "exit" } }
        #expect(String(decoding: heardTwo.output, as: UTF8.self) == ".\r\n")
        #expect(await one.ask(sh("printf %s \"$PWD $SWIFTTY_T\""))?.out == "/usr one")
        #expect(await two.ask(sh("printf %s \"$PWD\""))?.out == "/usr/bin")

        // Closing one ends its program and leaves the other as it was.
        one.close()
        await heardOne.wait { heardOne.closed }
        #expect(!heardOne.messages.contains { $0.ev == "exit" } && !heardTwo.closed)
        _ = await two.ask(BackendRequest(op: "run", text: "echo still here", cols: 80, rows: 24))
        await heardTwo.wait { heardTwo.messages.filter { $0.ev == "exit" }.count == 2 }
        #expect(String(decoding: heardTwo.output, as: UTF8.self).hasSuffix("still here\r\n"))
        #expect(Subprocess.run("/usr/bin/pgrep", ["-P", String(link.processID), "cat"]) == nil)

        // The backend goes with its last tab.
        two.close()
        await heardTwo.wait { heardTwo.closed }
    }

    // MARK: A backend that misbehaves

    /// A stand-in for the backend: a shell that writes what a test wants the app to read.
    private func standIn(_ steps: [String], patience: BackendLink.Patience = .init()) throws -> (BackendConnection, Listener) {
        let listener = Listener()
        let link = try BackendLink(executable: "/bin/sh", arguments: ["-c", steps.joined(separator: "; ")], patience: patience)
        return (BackendConnection(on: link) { listener.heard($0) }, listener)
    }

    /// For a stand-in that has to be ended: not the seconds a real backend is given.
    private let little = BackendLink.Patience(beforeTerminating: .milliseconds(100), beforeKilling: .milliseconds(100))

    /// The shell command that writes these bytes to its output.
    private func printing(_ data: Data) -> String {
        "printf '" + data.map { String(format: "\\%03o", $0) }.joined() + "'"
    }

    /// A frame for the first tab on a link. `length` is what its header claims, when that isn't the truth.
    private func frame(_ kind: Unicode.Scalar, _ payload: String = "", length: UInt32? = nil) -> Data {
        var frame = Data([UInt8(ascii: kind)])
        withUnsafeBytes(of: UInt32(1).bigEndian) { frame.append(contentsOf: $0) }
        withUnsafeBytes(of: (length ?? UInt32(payload.utf8.count)).bigEndian) { frame.append(contentsOf: $0) }
        return frame + Data(payload.utf8)
    }

    @Test func anAnswerThatCannotBeReadIsStillAnAnswer() async throws {
        let (backend, listener) = try standIn([
            printing(Backend.magic),
            "dd bs=1 count=1 >/dev/null 2>&1",   // until the request is there
            // The answer has a word where a number belongs; so has an event after it.
            printing(frame("J", #"{"re":1,"code":"zero"}"#)),
            printing(frame("J", #"{"ev":7}"#)),
            printing(frame("J", #"{"ev":"ready"}"#)),
            "cat >/dev/null",
        ])
        // Whoever asked hears nil instead of waiting for good, and the tab goes on.
        let answer = await backend.ask(BackendRequest(op: "plan", text: "ls"))
        #expect(answer == nil)
        await listener.wait { listener.messages.contains { $0.ev == "ready" } }
        #expect(listener.messages.count == 1 && !listener.closed)
        backend.close()
        await listener.wait { listener.closed }
    }

    @Test(.timeLimit(.minutes(1))) func aStreamThatCannotBeFollowedClosesTheLink() async throws {
        let cases: [(bad: Data, why: String)] = [
            // A frame longer than any the backend sends.
            (frame("O", length: UInt32(BackendLink.longestFrame) + 1), "more than Swiftty takes"),
            // A kind there isn't: with its payload, and with one it claims and never sends.
            (frame("X", "?"), "a kind Swiftty doesn't know (0x58)"),
            (frame("X", length: 100), "a kind Swiftty doesn't know (0x58)"),
            // A stretch of a file too short to say which request it answers, sent or only claimed.
            (frame("B", "ab"), "without the request it answers"),
            (frame("B", length: 3), "without the request it answers"),
        ]
        for (bad, why) in cases {
            let (backend, listener) = try standIn([printing(Backend.magic), printing(frame("O", "before")), printing(bad),
                                                   printing(frame("O", "after")), "cat >/dev/null"])
            // Whoever waits for an answer hears nil, and the tab why its backend is gone.
            let answer = await backend.ask(BackendRequest(op: "plan", text: "ls"))
            #expect(answer == nil)
            await listener.wait { listener.closed }
            #expect(listener.said?.contains(why) == true, "\(why): \(listener.said ?? "nothing said")")
            // What came before was still handed over; nothing after is taken for a frame.
            #expect(String(decoding: listener.output, as: UTF8.self) == "before")
        }
    }

    @Test func theEndOfWhatABackendSaidComesWithClosed() async throws {
        // Its output closes first; what it has to say comes later, and is long.
        let (backend, listener) = try standIn(["exec 1>&-", "sleep 0.3", "head -c 300000 /dev/zero | tr '\\0' . >&2",
                                               "echo 'the last words' >&2", "exit 3"])
        await listener.wait { listener.closed }
        // The end of it is kept, to the last word.
        let said = try #require(listener.said)
        #expect(said.hasSuffix("the last words") && said.count > 1900 && said.count <= 2000)
        #expect(backend.isClosed)
    }

    @Test(.timeLimit(.minutes(1))) func closedDoesNotWaitForWhatABackendLeftRunning() async throws {
        // It starts something that keeps its error output open for ten minutes, says so, and exits.
        let (_, listener) = try standIn(["sleep 600 >/dev/null </dev/null & echo \"left $!\" >&2", "exit 0"])
        await listener.wait { listener.closed }
        // What the backend itself wrote is there, without waiting for what it left behind.
        let said = try #require(listener.said)
        let left = try #require(said.hasPrefix("left ") ? Int32(said.dropFirst(5)) : nil, "said: \(said)")
        #expect(kill(left, SIGTERM) == 0)
    }

    @Test(.timeLimit(.minutes(1))) func aBackendThatWillNotGoIsMadeTo() async throws {
        // Its output is closed, it reads nothing, shrugs off being told to go, and would stay for good.
        let (backend, listener) = try standIn(["trap '' TERM", "exec 1>&-", "while :; do sleep 1; done"], patience: little)
        await listener.wait { listener.closed }
        #expect(await backend.ask(BackendRequest(op: "plan", text: "ls")) == nil)
    }

    @Test(.timeLimit(.minutes(1))) func aBackendThatReadsNoMoreIsEnded() async throws {
        // It closes its input, says it is ready, and stays for ten minutes.
        let (backend, listener) = try standIn(["exec 0<&-", printing(Backend.magic), printing(frame("J", #"{"ev":"ready"}"#)),
                                               "exec sleep 600"], patience: little)
        await listener.wait { listener.messages.contains { $0.ev == "ready" } }
        // What is written now has nobody to read it. That is an error, not a signal that
        // ends the tests, and it is the only thing here that ends the stand-in.
        backend.send(BackendRequest(op: "plan", text: "ls"))
        await listener.wait { listener.closed }
    }

    @Test func closedIsHeardInItsTurn() async throws {
        let binary = try #require(Backend.binary(for: Backend.localPlatform), "run scripts/build-backend.sh first")
        let link = try BackendLink(executable: binary.path, environment: ["HOME": "/var/empty", "PATH": "/usr/bin:/bin"])
        let heardOne = Listener(), heardTwo = Listener()
        let one = BackendConnection(on: link) { heardOne.heard($0) }
        one.send(BackendRequest(op: "init", cwd: "/"))
        await heardOne.wait { heardOne.messages.contains { $0.ev == "ready" } }

        // Hanging up says `closed` later, not while whoever hung up is still at it; what
        // was asked and not answered is answered nil just before.
        var answers: [BackendMessage?] = []
        one.request(BackendRequest(op: "plan", text: "ls")) { answers.append($0) }
        one.close()
        #expect(!heardOne.closed && answers.isEmpty)
        // The backend went with its last tab: a tab that comes now hears `closed` too, after the first.
        let two = BackendConnection(on: link) { heardTwo.heard($0) }
        #expect(!heardTwo.closed)
        await heardTwo.wait { heardTwo.closed }
        #expect(heardOne.closed && answers.count == 1 && answers[0] == nil)
        #expect(await two.ask(BackendRequest(op: "plan", text: "ls")) == nil)
    }

    @Test func typedInputReachesTheProgram() async throws {
        let (backend, listener, _) = try start(cwd: "/")
        await listener.wait { listener.messages.contains { $0.ev == "ready" } }
        _ = await backend.ask(BackendRequest(op: "run", text: "head -n 1", cols: 91, rows: 17))
        backend.type(Data("hello\n".utf8))
        await listener.wait { listener.messages.contains { $0.ev == "exit" } }
        // The terminal echoes what was typed, then head prints it.
        #expect(String(decoding: listener.output, as: UTF8.self) == "hello\r\nhello\r\n")
        backend.close()
    }
}
