import Foundation

/// Why a host couldn't be added, removed or written, in words for the person.
struct HostError: Error, Equatable, Sendable {
    var message: String
}

/// The person's ssh configuration: the hosts it names, and the file of Swiftty's own that
/// hosts set up in Swiftty are written to.
///
/// Swiftty writes `Host` entries only into its own file, `~/.ssh/swiftty_config`. The
/// person's `~/.ssh/config` is changed once, by one `Include` line at its top that brings
/// that file in; everything already in it stays as it is, byte for byte.
struct SSHConfig: Sendable {
    /// The home folder whose `.ssh` this is (a scratch folder in tests).
    var home = NSHomeDirectory()

    static let ownFileName = "swiftty_config"

    var directory: String { home + "/.ssh" }
    /// The person's own file.
    var file: String { directory + "/config" }
    /// Swiftty's file beside it.
    var ownFile: String { directory + "/" + Self.ownFileName }

    /// A host the configuration names.
    struct Entry: Equatable {
        var alias: String
        /// The address behind the alias, when the entry gives one.
        var address: String?
        /// The entry is one Swiftty wrote: a block of its own in Swiftty's file.
        var isOwn = false
    }

    // MARK: Reading

    /// The hosts ssh knows by name: the aliases (without wildcards) in the person's file
    /// and in every file it includes, with their addresses.
    func hosts() -> [Entry] { entries(from: file) }

    /// The hosts in Swiftty's own file, whether or not the person's file still includes it.
    func ownHosts() -> [Entry] { entries(from: ownFile) }

    /// True when the person's file brings Swiftty's file in for every host: an `Include`
    /// that names it, before the first `Host` or `Match`.
    var includesOwnFile: Bool {
        guard let text = try? String(contentsOfFile: file, encoding: .utf8) else { return false }
        for line in text.split(whereSeparator: \.isNewline) {
            guard let (keyword, value) = Self.directive(line) else { continue }
            switch keyword {
            case "host", "match":
                return false
            case "include":
                if Self.words(value).contains(where: { fnmatch(path(of: $0), ownFile, 0) == 0 }) { return true }
            default:
                break
            }
        }
        return false
    }

    /// True when ssh already has a host by this name: in the person's files, or in
    /// Swiftty's file (included or not).
    func knows(_ alias: String) -> Bool {
        (hosts() + ownHosts()).contains { $0.alias == alias }
    }

    /// Where the key Swiftty makes for a host is kept (the public half beside it, as `.pub`).
    func keyPath(for alias: String) -> String { directory + "/swiftty_" + alias }

    /// That key, as a host's entry names it.
    static func keyReference(for alias: String) -> String { "~/.ssh/swiftty_" + alias }

    /// A line's keyword (in lower case) and what follows it: "Keyword value" or
    /// "Keyword=value". Nil for an empty line and for a comment.
    private static func directive(_ raw: some StringProtocol) -> (keyword: String, value: String)? {
        let line = raw.trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty, !line.hasPrefix("#") else { return nil }
        let parts = line.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" || $0 == "=" })
        guard parts.count == 2 else { return nil }
        return (parts[0].lowercased(), parts[1].trimmingCharacters(in: CharacterSet(charactersIn: " \t=\"")))
    }

    private static func words(_ value: String) -> [String] {
        value.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
    }

    /// Where an `Include` looks: as written when it starts at the root, in the home folder
    /// for a `~`, and beside the configuration otherwise.
    private func path(of pattern: String) -> String {
        pattern.hasPrefix("~") ? home + pattern.dropFirst() : pattern.hasPrefix("/") ? pattern : directory + "/" + pattern
    }

    private func entries(from start: String) -> [Entry] {
        var found: [Entry] = []
        var seen = Set<String>()
        var visited = Set<String>()

        func read(_ path: String) {
            guard visited.insert(path).inserted, visited.count < 64,
                  let text = try? String(contentsOfFile: path, encoding: .utf8) else { return }
            let isOwnFile = path == ownFile
            var current: [Int] = []
            for line in text.split(whereSeparator: \.isNewline) {
                guard let (keyword, value) = Self.directive(line) else { continue }
                switch keyword {
                case "host":
                    current = []
                    let patterns = Self.words(value)
                    for alias in patterns
                    where !alias.contains(where: { "*?!".contains($0) }) && SSH.isValidDestination(alias) && seen.insert(alias).inserted {
                        current.append(found.count)
                        // (A block Swiftty wrote names one host. One that names several was
                        // changed by hand, and isn't Swiftty's to delete.)
                        found.append(Entry(alias: alias, isOwn: isOwnFile && patterns.count == 1))
                    }
                case "match":
                    current = []
                case "hostname":
                    for i in current where found[i].address == nil { found[i].address = value }
                case "include":
                    for pattern in Self.words(value) {
                        var g = glob_t()
                        if glob(self.path(of: pattern), 0, nil, &g) == 0 {
                            for i in 0..<Int(g.gl_pathc) { if let p = g.gl_pathv[i] { read(String(cString: p)) } }
                        }
                        globfree(&g)
                    }
                default:
                    break
                }
            }
        }
        read(start)
        return found
    }

    // MARK: A host set up in Swiftty

    /// A machine as the person described it, ready to be written as a `Host` entry.
    struct NewHost: Equatable, Sendable {
        /// The name ssh (and Swiftty) will know it by.
        var alias: String
        var hostName: String
        var user: String?
        var port: Int?
        /// The key ssh signs in with, when Swiftty made one for this host.
        var identityFile: String?

        /// What ssh is given to reach the machine while it has no entry yet: `user@host`,
        /// or an `ssh://` address when there is a port to say.
        var destination: String {
            let account = user.map { $0 + "@" } ?? ""
            guard let port else { return account + hostName }
            return "ssh://" + account + (hostName.contains(":") ? "[\(hostName)]" : hostName) + ":\(port)"
        }

        /// - Parameters:
        ///   - connectTo: `host`, `user@host`, `user@host:port`, or the same after `ssh://`.
        ///   - name: the name to give it; the host's own when empty.
        init(connectTo: String, name: String) throws(HostError) {
            var rest = Substring(connectTo.trimmingCharacters(in: .whitespaces))
            if rest.hasPrefix("ssh://") { rest = rest.dropFirst(6) }
            if rest.hasSuffix("/") { rest = rest.dropLast() }

            if let at = rest.lastIndex(of: "@") {
                user = String(rest[..<at])
                rest = rest[rest.index(after: at)...]
            }
            var portText: Substring?
            if rest.hasPrefix("["), let close = rest.firstIndex(of: "]") {
                // An IPv6 address in brackets, which is how it carries a port.
                let after = rest[rest.index(after: close)...]
                hostName = String(rest[rest.index(after: rest.startIndex)..<close])
                if after.hasPrefix(":") { portText = after.dropFirst() } else if !after.isEmpty { hostName = "" }
            } else if rest.count(where: { $0 == ":" }) == 1, let colon = rest.firstIndex(of: ":") {
                hostName = String(rest[..<colon])
                portText = rest[rest.index(after: colon)...]
            } else {
                // No colon, or a bare IPv6 address (which is all colons and has no port).
                hostName = String(rest)
            }

            guard Self.isValue(hostName), user.map(Self.isValue) ?? true else {
                throw HostError(message: "That doesn't look like something ssh can connect to. Use host, user@host or user@host:port.")
            }
            if let portText {
                guard let number = Int(portText), (1...65535).contains(number) else {
                    throw HostError(message: "“\(portText)” is not a port. A port is a number from 1 to 65535.")
                }
                port = number
            }
            alias = name.trimmingCharacters(in: .whitespaces)
            if alias.isEmpty { alias = hostName }
            guard Self.isValue(alias), !alias.contains(where: { "*?!,@:/[]=".contains($0) }) else {
                throw HostError(message: alias == hostName
                    ? "Give this host a name: its address can't be one."
                    : "A host's name can't have spaces, quotes or any of * ? ! , @ : / [ ] = # in it.")
            }
        }

        /// True for text that is one plain word in an ssh configuration: nothing that would
        /// end the value, start a comment, or be read as an option on ssh's command line.
        private static func isValue(_ s: String) -> Bool {
            SSH.isValidDestination(s) && !s.contains(where: { "#\"'\\".contains($0) })
        }

        /// The entry, as it is written.
        var block: String {
            var lines = ["Host \(alias)", "    HostName \(hostName)"]
            if let user { lines.append("    User \(user)") }
            if let port { lines.append("    Port \(port)") }
            // With a key of its own, the host is offered that key and no other.
            if let identityFile { lines += ["    IdentityFile \(identityFile)", "    IdentitiesOnly yes"] }
            return lines.joined(separator: "\n") + "\n"
        }
    }

    private static let ownFileHeader = """
    # The hosts set up in Swiftty. Swiftty writes this file, and ~/.ssh/config includes it.

    """
    private static let includeLines = """
    # The hosts set up in Swiftty.
    Include \(ownFileName)

    """

    /// Write a new host's entry into Swiftty's file, and make sure the person's file
    /// includes that file. Nothing is written for a name ssh already knows.
    func add(_ host: NewHost) throws(HostError) {
        guard !knows(host.alias) else {
            throw HostError(message: "Your ssh config already has a host named “\(host.alias)”. Choose it from the list, or give this one another name.")
        }
        do {
            var text = try contents(of: ownFile) ?? Data(Self.ownFileHeader.utf8)
            if text.last != UInt8(ascii: "\n") { text.append(UInt8(ascii: "\n")) }
            text.append(Data(("\n" + host.block).utf8))
            try replace(ownFile, with: text)
            try includeOwnFile()
        } catch {
            throw HostError(message: "The host couldn't be written into your ssh config. (\(error.localizedDescription))")
        }
        // Read it back as ssh would: an entry ssh doesn't see is no host to open tabs on.
        guard hosts().contains(where: { $0.alias == host.alias }) else {
            throw HostError(message: "“\(host.alias)” was written to ~/.ssh/\(Self.ownFileName), but your ssh config doesn't show it.")
        }
    }

    /// Put the `Include` of Swiftty's file at the top of the person's file, when it isn't
    /// there. What the file holds stays exactly as it is, after the new lines.
    func includeOwnFile() throws {
        guard !includesOwnFile else { return }
        var text = Data(Self.includeLines.utf8)
        if let existing = try contents(of: file) {
            text.append(UInt8(ascii: "\n"))
            text.append(existing)
        }
        try replace(file, with: text)
    }

    /// Take a host's entry out of Swiftty's file: its `Host` line and the options under it,
    /// and with them the key Swiftty made for the host, when the entry names it. The rest
    /// of the file stays. Entries in the person's own files are never touched.
    func delete(_ alias: String) throws(HostError) {
        do {
            guard let data = try contents(of: ownFile) else { return }
            var lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\n")
            guard let start = lines.firstIndex(where: { line in
                Self.directive(line).map { $0.keyword == "host" && Self.words($0.value) == [alias] } ?? false
            }) else { return }
            // The block's options: up to the last one before the next Host or Match. What
            // comes after them (empty lines, a comment) belongs to what follows.
            var end = start
            for i in lines.indices.dropFirst(start + 1) {
                guard let (keyword, _) = Self.directive(lines[i]) else { continue }
                if keyword == "host" || keyword == "match" { break }
                end = i
            }
            // The empty line that set the block apart goes with it.
            let first = start > 0 && lines[start - 1].trimmingCharacters(in: .whitespaces).isEmpty ? start - 1 : start
            let namesOwnKey = lines[start...end].contains { line in
                Self.directive(line).map { $0.keyword == "identityfile" && $0.value == Self.keyReference(for: alias) } ?? false
            }
            lines.removeSubrange(first...end)
            try replace(ownFile, with: Data(lines.joined(separator: "\n").utf8))
            if namesOwnKey {
                for path in [keyPath(for: alias), keyPath(for: alias) + ".pub"] where FileManager.default.fileExists(atPath: path) {
                    try FileManager.default.removeItem(atPath: path)
                }
            }
        } catch {
            throw HostError(message: "“\(alias)” couldn't be taken out of ~/.ssh/\(Self.ownFileName). (\(error.localizedDescription))")
        }
    }

    // MARK: Files

    /// What a file holds; nil when there is no such file. A file that is there and can't
    /// be read is an error, so that it is never taken for an empty one and written over.
    private func contents(of path: String) throws -> Data? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        return try Data(contentsOf: URL(fileURLWithPath: path))
    }

    /// Make the `.ssh` folder when there is none: the person's alone, as ssh wants it.
    func createDirectory() throws {
        guard !FileManager.default.fileExists(atPath: directory) else { return }
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    /// Write a file whole. An existing file keeps its permissions, and one that is a link
    /// (a config kept in a dotfiles folder) stays a link: the file it points at is written.
    /// A new file, and a new `.ssh` folder, are the person's alone, as ssh wants them.
    private func replace(_ path: String, with data: Data) throws {
        let files = FileManager.default
        try createDirectory()
        let target = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard files.fileExists(atPath: target.path) else {
            guard files.createFile(atPath: target.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: target.path])
            }
            return
        }
        let permissions = try files.attributesOfItem(atPath: target.path)[.posixPermissions]
        // (Written beside the file and moved over it, so a failure half way leaves the old file.)
        try data.write(to: target, options: .atomic)
        if let permissions { try files.setAttributes([.posixPermissions: permissions], ofItemAtPath: target.path) }
    }
}
