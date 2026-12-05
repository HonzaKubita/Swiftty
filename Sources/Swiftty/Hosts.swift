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
    }

    init(name: String, destination: String, source: Source, address: String? = nil) {
        id = "ssh:" + destination
        self.name = name
        self.destination = destination
        self.source = source
        self.address = address
    }
}

/// What Swiftty knows about ssh: which hosts the user has set up.
///
/// In this prototype a tab on another machine is this Mac's tab running `ssh <host>`.
enum SSH {
    /// True for something ssh takes as a destination and nothing else (not an option, no spaces).
    static func isValidDestination(_ s: String) -> Bool {
        !s.isEmpty && !s.hasPrefix("-") && !s.contains(where: { $0.isWhitespace || $0.isNewline })
            && s.unicodeScalars.allSatisfy { $0.value > 0x20 && $0.value != 0x7F }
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
