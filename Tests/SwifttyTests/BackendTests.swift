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
        private var waiters: [(check: () -> Bool, done: CheckedContinuation<Void, Never>)] = []

        func heard(_ event: BackendConnection.Event) {
            switch event {
            case .message(let message): messages.append(message)
            case .output(let data): output.append(data)
            case .closed: closed = true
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

    private func start(cwd: String) throws -> (BackendConnection, Listener) {
        let binary = try #require(Backend.binary(for: Backend.localPlatform), "run scripts/build-backend.sh first")
        let listener = Listener()
        let connection = try BackendConnection(executable: binary.path) { listener.heard($0) }
        connection.send(BackendRequest(op: "init", cwd: cwd))
        return (connection, listener)
    }

    @Test func runsACommandAndKeepsItsState() async throws {
        let (backend, listener) = try start(cwd: "/usr")
        await listener.wait { listener.messages.contains { $0.ev == "ready" } }
        #expect(listener.messages.last { $0.ev == "state" }?.cwd == "/usr")

        // A plan says which program will run, and where the others with its name are.
        let plan = try #require(await backend.ask(BackendRequest(op: "plan", text: "ls -l | wc"))?.plan)
        #expect(plan.action == "shell" && plan.message == "a pipe")
        let ls = try #require(await backend.ask(BackendRequest(op: "plan", text: "ls -l"))?.plan)
        #expect(ls.action == "run" && ls.path == "/bin/ls" && ls.spans.first == .init(loc: 0, len: 2, kind: "command"))

        // The reply comes before the output, and the output before the exit.
        let started = await backend.ask(BackendRequest(op: "run", text: "echo one $HOME/x", cols: 80, rows: 24))
        #expect(started?.result == "started" && listener.output.isEmpty)
        await listener.wait { listener.messages.contains { $0.ev == "exit" } }
        #expect(String(decoding: listener.output, as: UTF8.self) == "one \(NSHomeDirectory())/x\r\n")
        #expect(listener.messages.last?.code == 0)

        // cd is the backend's own; a line for the real shell hands its state back.
        let moved = await backend.ask(BackendRequest(op: "run", text: "cd bin"))
        #expect(moved?.result == "note" && moved?.note?.kind == "folder")
        listener.messages.removeAll()
        let viaShell = await backend.ask(BackendRequest(op: "run", text: "cd .. && export SWIFTTY_T=7; exit 3", cols: 80, rows: 24))
        #expect(viaShell?.viaShell == true)
        await listener.wait { listener.messages.contains { $0.ev == "exit" } }
        #expect(listener.messages.last?.code == 3)
        let entries = try #require(await backend.ask(BackendRequest(op: "list", dir: "/usr", prefix: "bi", limit: 10))?.entries)
        #expect(entries.map(\.n) == ["bin"] && entries[0].d)
        #expect(await backend.ask(BackendRequest(op: "sh", script: "printf %s \"$PWD\""))?.out == "/usr/bin")

        backend.close()
        await listener.wait { listener.closed }
    }

    @Test func aSecondTabStartsFromWhatTheFirstLearned() async throws {
        // The first backend reads the user's shell and says what it found.
        let (first, heard) = try start(cwd: "/")
        await heard.wait { heard.messages.contains { $0.ev == "boot" } }
        let boot = try #require(heard.messages.first { $0.ev == "boot" }?.boot)
        #expect(boot.env["PATH"]?.isEmpty == false)
        first.close()

        // Given that, the next one is ready before it has read anything itself, and still
        // reads the shell again afterwards.
        let binary = try #require(Backend.binary(for: Backend.localPlatform))
        let listener = Listener()
        let second = try BackendConnection(executable: binary.path) { listener.heard($0) }
        var marked = boot
        marked.env["SWIFTTY_TEST_MARK"] = "from the app"
        second.send(BackendRequest(op: "init", cwd: "/", boot: marked))
        await listener.wait { listener.messages.contains { $0.ev == "ready" } }
        #expect(listener.messages.first { $0.ev == "state" }?.env?["SWIFTTY_TEST_MARK"] == "from the app")
        #expect(!listener.messages.contains { $0.ev == "boot" })
        await listener.wait { listener.messages.contains { $0.ev == "boot" } }
        #expect(listener.messages.last { $0.ev == "state" }?.env?["SWIFTTY_TEST_MARK"] == nil)
        second.close()
    }

    @Test func typedInputReachesTheProgram() async throws {
        let (backend, listener) = try start(cwd: "/")
        await listener.wait { listener.messages.contains { $0.ev == "ready" } }
        _ = await backend.ask(BackendRequest(op: "run", text: "head -n 1", cols: 91, rows: 17))
        backend.type(Data("hello\n".utf8))
        await listener.wait { listener.messages.contains { $0.ev == "exit" } }
        // The terminal echoes what was typed, then head prints it.
        #expect(String(decoding: listener.output, as: UTF8.self) == "hello\r\nhello\r\n")
        backend.close()
    }
}
