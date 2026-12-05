import AppKit
import Observation

/// A machine tabs can run on: this Mac, or one reached with ssh.
@MainActor
@Observable
final class HostModel: Identifiable {
    enum Source { case local, sshConfig, added }

    let id: String
    let name: String
    /// What ssh is given to reach it (an alias from ~/.ssh/config, or user@host); nil for this Mac.
    let destination: String?
    let source: Source
    /// The address behind an ssh config alias, when the config names one.
    let address: String?
    /// The home directory shells see there (for "~" in titles and completion).
    private(set) var home: String?

    static let localId = "local"

    var isLocal: Bool { destination == nil }
    var title: String { isLocal ? "This Mac" : name }
    var symbol: String { isLocal ? "laptopcomputer" : "server.rack" }
    var subtitle: String {
        guard let destination else { return name }
        if let address, address != destination { return address }
        return source == .sshConfig ? "From your ssh config" : destination
    }

    /// This Mac.
    init() {
        id = Self.localId
        name = Host.current().localizedName ?? "This Mac"
        destination = nil
        source = .local
        address = nil
        home = NSHomeDirectory()
    }

    init(name: String, destination: String, source: Source, address: String? = nil) {
        id = "ssh:" + destination
        self.name = name
        self.destination = destination
        self.source = source
        self.address = address
    }

    func noteHome(_ path: String?) {
        if let path, !path.isEmpty, home != path { home = path }
    }

    /// The machine's files, for completion.
    var files: ShellHost {
        guard let destination else { return .local }
        return ShellHost(id: id, isLocal: false, list: { directory, prefix, limit in
            await SSH.list(directory, prefix: prefix, limit: limit, on: destination)
        }, names: { directories in
            await SSH.names(in: directories, on: destination)
        })
    }

    /// How to start a shell there, with Swiftty's integration loaded.
    func launch(cwd: String?) -> ShellProcess.Launch {
        let probes = PluginRegistry.shared.probes
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("SWIFTTY_") }
        environment["TERM"] = "xterm-256color"
        environment["COLORTERM"] = "truecolor"
        environment["TERM_PROGRAM"] = "Swiftty"
        environment["TERM_PROGRAM_VERSION"] = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        if environment["LANG"] == nil && environment["LC_ALL"] == nil {
            let locale = Locale.current
            let language = locale.language.languageCode?.identifier ?? "en"
            environment["LANG"] = "\(language)_\(locale.region?.identifier ?? "US").UTF-8"
        }
        guard let destination else {
            environment["SHELL"] = LoginShell.executable
            return ShellProcess.Launch(executable: "/bin/sh", arguments: ["-c", ShellIntegration.launcher(probes: probes)],
                                       environment: environment, cwd: cwd ?? NSHomeDirectory())
        }
        // ssh runs here; the launcher travels with it and sets the integration up over there.
        return ShellProcess.Launch(
            executable: SSH.executable,
            arguments: SSH.options(interactive: true) + ["-t", "--", destination,
                                                         SSH.remoteCommand(ShellIntegration.launcher(probes: probes, cwd: cwd))],
            environment: environment, cwd: NSHomeDirectory())
    }
}

/// Running things on other machines through the system's ssh.
///
/// Every tab on a host shares one connection (ssh's ControlMaster), so a second tab opens
/// at once without signing in again, and completion can list remote folders over it.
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
            // The first tab opens the connection and leaves it for the others.
            o += ["-o", "ControlMaster=auto", "-o", "ControlPersist=120"]
        } else {
            // Background work never asks for a password or a host key.
            o += ["-o", "ControlMaster=no", "-o", "BatchMode=yes", "-o", "ConnectTimeout=5"]
        }
        return o
    }

    /// True for something ssh takes as a destination and nothing else (not an option, no spaces).
    static func isValidDestination(_ s: String) -> Bool {
        !s.isEmpty && !s.hasPrefix("-") && !s.contains(where: { $0.isWhitespace || $0.isNewline })
            && s.unicodeScalars.allSatisfy { $0.value > 0x20 && $0.value != 0x7F }
    }

    static func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    /// A command line for the remote login shell that runs `script` with sh, keeping the
    /// terminal as its input. The script is encoded, so the login shell (which may be
    /// fish or csh) sees nothing it could read differently.
    static func remoteCommand(_ script: String) -> String {
        let encoded = Data(script.utf8).base64EncodedString()
        return "exec sh -c 'eval \"$(printf %s \(encoded) | base64 -d)\"'"
    }

    /// Entries of a remote folder; nil when it can't be reached or read.
    static func list(_ directory: String, prefix: String, limit: Int, on destination: String) async -> [DirectoryEntry]? {
        let base = directory.isEmpty ? "/" : directory
        let command = "ls -1ApL -- \(quote(base)) 2>/dev/null; true"
        let arguments = options(interactive: false) + ["--", destination, command]
        return await Task.detached(priority: .userInitiated) { () -> [DirectoryEntry]? in
            guard let out = Subprocess.run(executable, arguments) else { return nil }
            let wanted = prefix.lowercased()
            var entries: [DirectoryEntry] = []
            for line in out.split(whereSeparator: \.isNewline) {
                let isDirectory = line.hasSuffix("/")
                let name = String(isDirectory ? line.dropLast() : line)
                guard !name.isEmpty, wanted.isEmpty || name.lowercased().hasPrefix(wanted) else { continue }
                entries.append(DirectoryEntry(name: name, isDirectory: isDirectory))
                if entries.count >= limit { break }
            }
            return entries
        }.value
    }

    /// The names of the files in several remote folders (the programs on a PATH), in one round trip.
    static func names(in directories: [String], on destination: String) async -> [String]? {
        guard !directories.isEmpty else { return [] }
        let command = "ls -1Ap -- \(directories.map(quote).joined(separator: " ")) 2>/dev/null; true"
        let arguments = options(interactive: false) + ["--", destination, command]
        return await Task.detached(priority: .userInitiated) { () -> [String]? in
            guard let out = Subprocess.run(executable, arguments) else { return nil }
            // ls prints "folder:" before each folder's names, and a blank line between folders.
            let headers = Set(directories.map { $0 + ":" })
            return out.split(whereSeparator: \.isNewline).map(String.init)
                .filter { !$0.hasSuffix("/") && !headers.contains($0) }
        }.value
    }

    /// The hosts ~/.ssh/config names (aliases without wildcards), with their addresses.
    static func configuredHosts() -> [(alias: String, address: String?)] {
        var found: [(String, String?)] = []
        var seen = Set<String>()
        var visited = Set<String>()
        let sshDirectory = NSHomeDirectory() + "/.ssh"

        func read(_ path: String) {
            guard visited.insert(path).inserted, visited.count < 64,
                  let text = try? String(contentsOfFile: path, encoding: .utf8) else { return }
            var current: [Int] = []
            for raw in text.split(whereSeparator: \.isNewline) {
                let line = raw.trimmingCharacters(in: .whitespaces)
                guard !line.isEmpty, !line.hasPrefix("#") else { continue }
                // "Keyword value" or "Keyword=value".
                let parts = line.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" || $0 == "=" })
                guard parts.count == 2 else { continue }
                let value = parts[1].trimmingCharacters(in: CharacterSet(charactersIn: " \t=\""))
                switch parts[0].lowercased() {
                case "host":
                    current = []
                    for alias in value.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
                    where !alias.contains(where: { "*?!".contains($0) }) && isValidDestination(alias) && seen.insert(alias).inserted {
                        current.append(found.count)
                        found.append((alias, nil))
                    }
                case "match":
                    current = []
                case "hostname":
                    for i in current where found[i].1 == nil { found[i].1 = value }
                case "include":
                    for pattern in value.split(separator: " ").map(String.init) {
                        let expanded = pattern.hasPrefix("~") ? NSHomeDirectory() + pattern.dropFirst()
                            : pattern.hasPrefix("/") ? pattern : sshDirectory + "/" + pattern
                        var g = glob_t()
                        if glob(expanded, 0, nil, &g) == 0 {
                            for i in 0..<Int(g.gl_pathc) { if let p = g.gl_pathv[i] { read(String(cString: p)) } }
                        }
                        globfree(&g)
                    }
                default:
                    break
                }
            }
        }
        read(sshDirectory + "/config")
        return found.map { (alias: $0.0, address: $0.1) }
    }
}
