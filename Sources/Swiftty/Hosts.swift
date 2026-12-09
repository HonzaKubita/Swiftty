import AppKit
import Observation
import os

/// A machine tabs can run on: this Mac, or one reached with ssh.
@MainActor
@Observable
final class HostModel: Identifiable {
    let id: String
    let name: String
    /// What ssh is given to reach it: its name in the ssh config. Nil for this Mac.
    let destination: String?
    /// The address behind the name, when the ssh config gives one.
    let address: String?
    /// Its ssh config entry is one Swiftty wrote (and can delete again).
    let entryIsSwifttys: Bool
    static let localId = "local"

    var isLocal: Bool { destination == nil }
    var title: String { isLocal ? "This Mac" : name }
    var symbol: String { isLocal ? "laptopcomputer" : "server.rack" }
    var subtitle: String {
        guard let destination else { return name }
        if let address, address != destination { return address }
        return "From your ssh config"
    }

    /// This Mac.
    init() {
        id = Self.localId
        name = Host.current().localizedName ?? "This Mac"
        destination = nil
        address = nil
        entryIsSwifttys = false
    }

    /// A host ssh knows by `name`.
    init(name: String, address: String? = nil, entryIsSwifttys: Bool = false) {
        id = Self.id(of: name)
        self.name = name
        destination = name
        self.address = address
        self.entryIsSwifttys = entryIsSwifttys
    }

    /// A machine that is on no list: a tab is opened on it this once.
    init(visiting destination: String) {
        id = Self.id(of: destination)
        name = destination.hasPrefix("ssh://") ? String(destination.dropFirst(6)) : destination
        self.destination = destination
        address = nil
        entryIsSwifttys = false
    }

    /// The id of the host ssh knows by `name`.
    nonisolated static func id(of name: String) -> String { "ssh:" + name }
}

/// Reaching other machines through the system's ssh.
///
/// A tab on another machine first connects in the tab itself, so passwords, passphrases
/// and host-key questions work as they always do. That connection is shared (ssh's
/// ControlMaster): detecting the machine, installing the backend and talking to it all
/// ride on it without signing in again.
enum SSH {
    #if DEBUG
    /// SWIFTTY_DEBUG_SSH: a stand-in for ssh, for trying the remote path without a server.
    static let executable = ProcessInfo.processInfo.environment["SWIFTTY_DEBUG_SSH"] ?? "/usr/bin/ssh"
    #else
    static let executable = "/usr/bin/ssh"
    #endif

    /// Where the shared connections' sockets live. Kept short: socket paths have a length limit.
    private static let controlDirectory: String = {
        let dir = NSHomeDirectory() + "/.cache/swiftty/ssh"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        return dir
    }()

    static func options(interactive: Bool) -> [String] {
        var o = ["-o", "ControlPath=\(controlDirectory)/%C"]
        if interactive {
            // The first connection stays open for the others.
            o += ["-o", "ControlMaster=auto", "-o", "ControlPersist=600"]
        } else {
            // Background work never asks for a password or a host key.
            o += ["-o", "ControlMaster=no", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10"]
        }
        return o
    }

    static func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    /// A command line for the remote login shell that runs `script` with sh. The script is
    /// encoded, so the login shell (which may be fish or csh) sees nothing it could read differently.
    static func remoteCommand(_ script: String) -> String {
        let encoded = Data(script.utf8).base64EncodedString()
        return "exec sh -c 'eval \"$(printf %s \(encoded) | base64 -d)\"'"
    }

    // MARK: The backend on the other machine

    /// Where the backend lives there, under the home folder. The version is in the name, so
    /// installing never writes over a backend that tabs are running on.
    static let backendPath = ".local/share/swiftty/swiftty-backend-" + Backend.version

    /// What the other machine is, and whether it has the backend.
    struct Machine: Equatable {
        var system: String      // uname -s
        var machine: String     // uname -m
        /// What tells the installed backend from another build: the SHA-256 of its file, or
        /// its size in bytes on a machine with no tool to work that out. Empty when there is none.
        var installed: String

        /// True when the backend there is this file, byte for byte (as far as can be told).
        func has(_ binary: URL) -> Bool {
            guard !installed.isEmpty, let data = try? Data(contentsOf: binary, options: .mappedIfSafe) else { return false }
            return installed == PluginScript.digest(of: data) || installed == String(data.count)
        }

        var platform: String? { Backend.platform(system: system, machine: machine) }
        var description: String { system + " " + machine }
    }

    /// Prints what the machine is in an escape sequence terminals don't show.
    private static let detectScript = """
    f="$HOME/\(backendPath)"
    n=
    if [ -x "$f" ]; then
      n=$( (sha256sum "$f" || shasum -a 256 "$f") 2>/dev/null | cut -d' ' -f1)
      [ -n "$n" ] || n=$(wc -c < "$f" | tr -d ' ')
    fi
    printf '\\033]7337;swiftty-host;%s;%s;%s\\007' "$(uname -s)" "$(uname -m)" "$n"
    """

    /// The ssh command that connects (asking for whatever it needs) and reports the machine.
    static func detectCommand(_ destination: String) -> [String] {
        [executable] + options(interactive: true) + ["--", destination, remoteCommand(detectScript)]
    }

    /// Find the machine report in what the detect command printed.
    static func machine(in output: Data) -> Machine? {
        let text = String(decoding: output, as: UTF8.self)
        guard let start = text.range(of: "\u{1b}]7337;swiftty-host;", options: .backwards),
              let end = text.range(of: "\u{07}", range: start.upperBound..<text.endIndex) else { return nil }
        let fields = text[start.upperBound..<end.lowerBound].split(separator: ";", omittingEmptySubsequences: false)
        guard fields.count == 3, !fields[0].isEmpty else { return nil }
        return Machine(system: String(fields[0]), machine: String(fields[1]), installed: String(fields[2]))
    }

    /// Copy a backend to the machine over the shared connection, and remove the backends of
    /// other versions it replaces. (A tab still running on an old one keeps running: the
    /// system holds a deleted program until it ends.) Returns what went wrong, if anything.
    static func install(_ binary: URL, on destination: String) async -> String? {
        let script = """
        d="$HOME/\((backendPath as NSString).deletingLastPathComponent)"
        f="$HOME/\(backendPath)"
        mkdir -p "$d" && cat > "$f.new" && chmod 755 "$f.new" && mv -f "$f.new" "$f" || exit 1
        for old in "$d"/swiftty-backend-*; do
          [ "$old" = "$f" ] || rm -f "$old"
        done
        """
        guard let file = try? FileHandle(forReadingFrom: binary) else { return "The backend for that machine is missing from Swiftty." }
        return await run(script, on: destination, input: file)
    }

    /// Removes the backend from the machine it runs on: every version of it, and its folder
    /// when nothing else is in it.
    static let removeScript = """
    d="$HOME/\((backendPath as NSString).deletingLastPathComponent)"
    rm -f "$d"/swiftty-backend-* || exit 1
    rmdir "$d" 2>/dev/null
    exit 0
    """

    /// Remove Swiftty's backend from the machine over the shared connection. (Tabs running
    /// on it keep running, as above.) Returns what went wrong, if anything.
    static func removeBackend(from destination: String) async -> String? {
        await run(removeScript, on: destination, input: .nullDevice)
    }

    /// Run a script on the machine over the shared connection, to its end. Returns what
    /// went wrong, if anything.
    private static func run(_ script: String, on destination: String, input: FileHandle) async -> String? {
        let ssh = Process()
        ssh.executableURL = URL(fileURLWithPath: executable)
        ssh.arguments = options(interactive: false) + ["--", destination, remoteCommand(script)]
        ssh.standardInput = input
        ssh.standardOutput = FileHandle.nullDevice
        switch await finish(ssh) {
        case .exited(status: 0, _): return nil
        case .exited(let status, let said): return said.isEmpty ? "ssh ended with code \(status)" : said
        case .cancelled: return "ssh was stopped."
        case .notStarted(let why): return why
        }
    }

    /// How a program that was run to its end came out.
    enum Outcome: Equatable {
        /// It ran and ended by itself. `said` is what it wrote to its error output.
        case exited(status: Int32, said: String)
        /// The task was cancelled: the program was ended, or never started.
        case cancelled
        case notStarted(String)
    }

    /// Start a program and wait for its end without holding a thread, collecting what it
    /// writes to its error output. Cancelling the task asks the program to end (SIGTERM);
    /// either way this returns only once the program has ended.
    static func finish(_ program: Process) async -> Outcome {
        let errors = Pipe()
        program.standardError = errors
        // The program's end, for the one place below that waits for it. The termination
        // handler may come before that wait or after it has begun.
        enum Exit { case notYet, awaited(CheckedContinuation<Int32, Never>), status(Int32) }
        let exit = OSAllocatedUnfairLock(initialState: Exit.notYet)
        program.terminationHandler = { program in
            let status = program.terminationStatus
            let waiting = exit.withLock { exit -> CheckedContinuation<Int32, Never>? in
                defer { exit = .status(status) }
                if case .awaited(let waiting) = exit { return waiting }
                return nil
            }
            waiting?.resume(returning: status)
        }
        // A cancellation that comes before the program has started keeps it from starting;
        // one that comes while it runs ends it; one that comes after its end does nothing.
        enum Phase { case waiting, running, cancelled }
        let phase = OSAllocatedUnfairLock(initialState: Phase.waiting)
        return await withTaskCancellationHandler {
            let start: Result<Bool, any Error> = phase.withLock { phase in
                guard phase == .waiting else { return .success(false) }
                do {
                    try program.run()
                    phase = .running
                    return .success(true)
                } catch {
                    return .failure(error)
                }
            }
            switch start {
            case .success(true): break
            case .success(false): return .cancelled
            case .failure(let error): return .notStarted(String(describing: error))
            }
            // Read as it comes (a pipe that fills up would stall the program), to its end.
            var said = Data()
            do {
                for try await byte in errors.fileHandleForReading.bytes { said.append(byte) }
            } catch {
                // The reading was cut short: the task was cancelled. What was said so far is
                // enough, and the program's end is still waited for below.
            }
            // A continuation, which a cancelled task waits on like any other: the handler
            // above is what resumes it.
            let status = await withCheckedContinuation { (waiting: CheckedContinuation<Int32, Never>) in
                let ended = exit.withLock { exit -> Int32? in
                    if case .status(let status) = exit { return status }
                    exit = .awaited(waiting)
                    return nil
                }
                if let ended { waiting.resume(returning: ended) }
            }
            if Task.isCancelled, status != 0 { return .cancelled }
            return .exited(status: status, said: String(decoding: said, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        } onCancel: {
            phase.withLock { phase in
                if phase == .running { program.terminate() }
                phase = .cancelled
            }
        }
    }

    /// The ssh command whose input and output are the backend's, on the shared connection.
    static func backendCommand(_ destination: String) -> [String] {
        options(interactive: false) + ["-T", "--", destination, "exec \"$HOME/\(backendPath)\""]
    }

    /// True for something ssh takes as a destination and nothing else (not an option, no spaces).
    static func isValidDestination(_ s: String) -> Bool {
        !s.isEmpty && !s.hasPrefix("-") && !s.contains(where: { $0.isWhitespace || $0.isNewline })
            && s.unicodeScalars.allSatisfy { $0.value > 0x20 && $0.value != 0x7F }
    }
}
