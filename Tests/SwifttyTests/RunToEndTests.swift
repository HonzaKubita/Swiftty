import Foundation
import Testing
@testable import Swiftty

/// Running a program to its end without holding a thread (how the backend is copied to a
/// server), and ending it by cancelling the task.
@Suite struct RunToEndTests {
    private func program(_ executable: String, _ arguments: [String]) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        return process
    }

    @Test func aProgramThatEndsWellSaysNothing() async {
        #expect(await SSH.finish(program("/usr/bin/true", [])) == .exited(status: 0, said: ""))
    }

    @Test func aFailureComesBackWithWhatTheProgramSaid() async {
        let outcome = await SSH.finish(program("/bin/sh", ["-c", "echo ' no route to host ' >&2; exit 255"]))
        #expect(outcome == .exited(status: 255, said: "no route to host"))
    }

    @Test func aLongComplaintDoesntStallTheProgram() async {
        // More than a pipe holds: it only ends if what it writes is read while it runs.
        let outcome = await SSH.finish(program("/bin/sh", ["-c", "head -c 300000 /dev/zero | tr '\\0' x >&2; exit 3"]))
        guard case .exited(status: 3, let said) = outcome else {
            Issue.record("ended as \(outcome)")
            return
        }
        #expect(said.count == 300_000)
    }

    @Test func aProgramThatCantStartSaysWhy() async {
        guard case .notStarted(let why) = await SSH.finish(program("/nonexistent/ssh", [])) else {
            Issue.record("it started")
            return
        }
        #expect(!why.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func cancellingTheTaskEndsTheProgramAndWaitsForItsEnd() async throws {
        let sleep = program("/bin/sleep", ["600"])
        let task = Task { await SSH.finish(sleep) }
        while !sleep.isRunning { try await Task.sleep(for: .milliseconds(10)) }
        task.cancel()
        #expect(await task.value == .cancelled)
        // It has ended by the time the task has: its status is there to read (asking a
        // program that still runs for its status is an error), and it is the signal's.
        #expect(!sleep.isRunning)
        #expect(sleep.terminationReason == .uncaughtSignal)
        #expect(sleep.terminationStatus == SIGTERM)
    }

    @Test(.timeLimit(.minutes(1))) func cancellingManyTimesOverNeverReturnsEarly() async throws {
        for _ in 0..<40 {
            let sleep = program("/bin/sleep", ["600"])
            let task = Task { await SSH.finish(sleep) }
            while !sleep.isRunning { await Task.yield() }
            task.cancel()
            #expect(await task.value == .cancelled)
            #expect(!sleep.isRunning)
        }
    }

    @Test func aTaskCancelledBeforehandStartsNothing() async {
        let sleep = program("/bin/sleep", ["600"])
        let task = Task { () -> SSH.Outcome in
            withUnsafeCurrentTask { $0?.cancel() }
            return await SSH.finish(sleep)
        }
        #expect(await task.value == .cancelled)
        #expect(!sleep.isRunning)
    }
}
