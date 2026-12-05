import Foundation

/// Running a line inside zsh, with Swiftty's environment going in and zsh's coming back.
///
/// Swiftty's own command language is small. For pipes, loops, the functions and
/// aliases of the user's startup files (`conda activate`, `nvm use`), a line runs in
/// `zsh -i -c` instead. When it ends, zsh writes its folder, environment, aliases and
/// function names into a folder Swiftty reads, so `cd`, `export` and `conda activate`
/// done there carry over to the tab.
enum Zsh {
    static let executable = "/bin/zsh"

    /// What zsh left behind after a line.
    struct Snapshot: Sendable, Equatable {
        var cwd: String?
        var environment: [String: String]
        var aliases: [String: String]
        var functions: Set<String>
    }

    /// Runs `$SWIFTTY_COMMAND`, then saves the shell's state under `$SWIFTTY_STATE`.
    private static let script = #"""
    __swiftty_c=$SWIFTTY_COMMAND __swiftty_d=$SWIFTTY_STATE
    unset SWIFTTY_COMMAND SWIFTTY_STATE
    eval "$__swiftty_c"
    __swiftty_s=$?
    {
      print -rn -- "$PWD" > "$__swiftty_d/cwd"
      command env -0 > "$__swiftty_d/env"
      for __swiftty_k __swiftty_v in "${(@kv)aliases}"; do print -rN -- "$__swiftty_k" "$__swiftty_v"; done > "$__swiftty_d/aliases"
      print -rN -- ${(k)functions} > "$__swiftty_d/functions"
    } 2>/dev/null
    exit $__swiftty_s
    """#

    /// How to start zsh for one line. `login` also reads the login files (used once, at launch).
    static func launch(_ line: String, stateFolder: String, environment: [String: String], cwd: String,
                       login: Bool = false) -> ShellProcess.Launch {
        var environment = environment
        environment["SWIFTTY_COMMAND"] = line
        environment["SWIFTTY_STATE"] = stateFolder
        return ShellProcess.Launch(executable: executable, arguments: (login ? ["-l"] : []) + ["-i", "-c", script],
                                   environment: environment, cwd: cwd)
    }

    /// An empty folder for zsh to write its state into.
    static func prepare(stateFolder: String) {
        let fm = FileManager.default
        try? fm.removeItem(atPath: stateFolder)
        try? fm.createDirectory(atPath: stateFolder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    /// Read what zsh saved; nil when it didn't get to save (the line ended with `exit` or `exec`).
    static func read(stateFolder: String) -> Snapshot? {
        let fm = FileManager.default
        guard let env = fm.contents(atPath: stateFolder + "/env") else { return nil }
        func fields(_ name: String) -> [String] {
            (fm.contents(atPath: stateFolder + "/" + name) ?? Data()).split(separator: 0, omittingEmptySubsequences: false)
                .map { String(decoding: $0, as: UTF8.self) }
        }
        var environment: [String: String] = [:]
        for entry in env.split(separator: 0) {
            guard let eq = entry.firstIndex(of: UInt8(ascii: "=")) else { continue }
            let key = String(decoding: entry[entry.startIndex..<eq], as: UTF8.self)
            environment[key] = String(decoding: entry[entry.index(after: eq)...], as: UTF8.self)
        }
        var aliases: [String: String] = [:]
        let pairs = fields("aliases")
        for i in stride(from: 0, to: pairs.count - 1, by: 2) where !pairs[i].isEmpty { aliases[pairs[i]] = pairs[i + 1] }
        let cwd = fm.contents(atPath: stateFolder + "/cwd").map { String(decoding: $0, as: UTF8.self) }
        return Snapshot(cwd: cwd.flatMap { $0.isEmpty ? nil : $0 }, environment: clean(environment),
                        aliases: aliases, functions: Set(fields("functions").filter { !$0.isEmpty }))
    }

    /// An environment as Swiftty keeps it: without what belongs to one shell process, and
    /// with path lists free of the repeats startup files add each time they run.
    static func clean(_ environment: [String: String]) -> [String: String] {
        var out = environment.filter { !$0.key.hasPrefix("SWIFTTY_") && !["_", "SHLVL", "PWD", "OLDPWD"].contains($0.key) }
        for key in ["PATH", "MANPATH", "INFOPATH", "FPATH"] {
            guard let value = out[key] else { continue }
            var seen = Set<Substring>()
            out[key] = value.split(separator: ":", omittingEmptySubsequences: false)
                .filter { seen.insert($0).inserted }.joined(separator: ":")
        }
        return out
    }

    /// The environment, aliases and functions of the user's zsh, read once when Swiftty starts
    /// (an app launched from the Dock has almost no PATH of its own).
    static let startup: Task<Snapshot, Never> = Task.detached(priority: .userInitiated) {
        var base = ProcessInfo.processInfo.environment
        base["TERM"] = "xterm-256color"
        base["COLORTERM"] = "truecolor"
        base["TERM_PROGRAM"] = "Swiftty"
        base["TERM_PROGRAM_VERSION"] = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        if base["LANG"] == nil && base["LC_ALL"] == nil {
            let locale = Locale.current
            // Only a locale the system has: "en_CZ" doesn't exist, and programs then fall back to ASCII.
            let wanted = "\(locale.language.languageCode?.identifier ?? "en")_\(locale.region?.identifier ?? "US").UTF-8"
            base["LANG"] = FileManager.default.fileExists(atPath: "/usr/share/locale/" + wanted) ? wanted : "en_US.UTF-8"
        }
        base["SHELL"] = executable
        if base["HOME"] == nil { base["HOME"] = NSHomeDirectory() }
        let fallback = Snapshot(cwd: nil, environment: clean(base), aliases: [:], functions: [])

        let folder = NSTemporaryDirectory() + "swiftty-startup-\(UUID().uuidString)"
        prepare(stateFolder: folder)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let launch = Zsh.launch(":", stateFolder: folder, environment: base, cwd: NSHomeDirectory(), login: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: launch.executable)
        p.arguments = launch.arguments
        p.environment = launch.environment
        p.currentDirectoryURL = URL(fileURLWithPath: NSHomeDirectory())
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return fallback }
        // Startup files that wait for something must not keep every tab waiting.
        let deadline = Date().addingTimeInterval(8)
        while p.isRunning, Date() < deadline { usleep(20_000) }
        if p.isRunning { p.terminate() }
        guard var snapshot = read(stateFolder: folder), snapshot.environment["PATH"] != nil else { return fallback }
        snapshot.cwd = nil
        return snapshot
    }
}
