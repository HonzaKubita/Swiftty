import Foundation
import Testing
@testable import Swiftty

/// Test helper: a home folder of its own, with whatever ssh configuration a test gives it.
/// Nothing here reads or writes the real `~/.ssh`.
struct ScratchHome {
    let config: SSHConfig

    init() {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("swiftty-ssh-\(UUID().uuidString)").path
        config = SSHConfig(home: home)
    }

    /// Give the home a `~/.ssh/config` (or another file beside it) holding `text`.
    func write(_ text: String, to name: String = "config", permissions: Int = 0o600) throws {
        try FileManager.default.createDirectory(atPath: config.directory, withIntermediateDirectories: true)
        let path = config.directory + "/" + name
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: path)
    }

    func read(_ name: String = "config") throws -> String {
        try String(contentsOfFile: config.directory + "/" + name, encoding: .utf8)
    }

    func permissions(of name: String) throws -> Int {
        let path = name.isEmpty ? config.directory : config.directory + "/" + name
        return try #require(FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int)
    }

    func remove() { try? FileManager.default.removeItem(atPath: config.home) }
}

/// Reading the ssh configuration, and writing the hosts set up in Swiftty into it.
@Suite struct SSHConfigTests {
    /// A configuration of the kind people have: a comment, an option for every host, an
    /// alias for git, a server, wildcards and a Match block.
    private let theirs = """
    # My machines.
    AddKeysToAgent yes
    Include work/*.conf

    Host github.com
        User git
        IdentityFile ~/.ssh/github

    Host vps
        HostName 203.0.113.7
        User root

    Match host *.internal
        ProxyJump bastion

    Host *
        ServerAliveInterval 60

    """

    private func host(_ connectTo: String, name: String = "") throws -> SSHConfig.NewHost {
        try SSHConfig.NewHost(connectTo: connectTo, name: name)
    }

    // MARK: Reading

    @Test func theHostsAConfigNamesAreReadWithTheirAddresses() throws {
        let home = ScratchHome()
        defer { home.remove() }
        try home.write(theirs)
        try FileManager.default.createDirectory(atPath: home.config.directory + "/work", withIntermediateDirectories: true)
        try home.write("Host build1 build2\n  HostName=10.0.0.5\n", to: "work/build.conf")

        #expect(home.config.hosts() == [
            .init(alias: "build1", address: "10.0.0.5"),
            .init(alias: "build2", address: "10.0.0.5"),
            .init(alias: "github.com"),
            .init(alias: "vps", address: "203.0.113.7"),
        ])
    }

    @Test func aHomeWithNoConfigHasNoHosts() {
        let home = ScratchHome()
        #expect(home.config.hosts().isEmpty)
        #expect(home.config.ownHosts().isEmpty)
        #expect(!home.config.includesOwnFile)
    }

    // MARK: What the person types

    @Test func whatIsTypedBecomesAnEntry() throws {
        #expect(try host("devbox").block == "Host devbox\n    HostName devbox\n")
        #expect(try host("me@devbox.example.com").block == "Host devbox.example.com\n    HostName devbox.example.com\n    User me\n")
        #expect(try host("ssh://me@devbox.example.com:2222/", name: " Dev ").block
                == "Host Dev\n    HostName devbox.example.com\n    User me\n    Port 2222\n")
        // An IPv6 address carries its port in brackets, and can't be the host's name.
        #expect(try host("me@[2001:db8::1]:2222", name: "six")
                == SSHConfig.NewHost(connectTo: "me@2001:db8::1", name: "six").with(port: 2222))
        #expect(try host("2001:db8::1", name: "six").block == "Host six\n    HostName 2001:db8::1\n")
        #expect(throws: HostError.self) { try host("2001:db8::1") }
    }

    @Test func whatSshCouldReadDifferentlyIsRefused() {
        for connectTo in ["", "-oProxyCommand=evil", "me@", "@devbox", "dev box", "devbox:0", "devbox:70000", "devbox:ssh",
                          "devbox#x", "dev\"box", "devbox\nHost *", "[::1]x"] {
            #expect(throws: HostError.self, "\(connectTo)") { try host(connectTo) }
        }
        for name in ["two words", "all*", "a,b", "me@devbox", "-v", "dev#box", "a=b"] {
            #expect(throws: HostError.self, "\(name)") { try host("devbox", name: name) }
        }
    }

    // MARK: Writing

    @Test func aNewHostGoesIntoSwifttysFileAndTheConfigIncludesIt() throws {
        let home = ScratchHome()
        defer { home.remove() }
        try home.write(theirs, permissions: 0o640)

        try home.config.add(host("me@devbox.example.com:2222", name: "devbox"))

        // Their file: two lines at the top, and everything it held after them, as it was.
        #expect(try home.read() == "# The hosts set up in Swiftty.\nInclude swiftty_config\n\n" + theirs)
        #expect(try home.permissions(of: "config") == 0o640)
        #expect(try home.read("swiftty_config") == """
        # The hosts set up in Swiftty. Swiftty writes this file, and ~/.ssh/config includes it.

        Host devbox
            HostName devbox.example.com
            User me
            Port 2222

        """)
        #expect(try home.permissions(of: "swiftty_config") == 0o600)
        #expect(home.config.includesOwnFile)
        #expect(home.config.hosts().first == .init(alias: "devbox", address: "devbox.example.com", isOwn: true))
        #expect(home.config.hosts().filter(\.isOwn).count == 1)

        // The next host: their file is not written again.
        try home.config.add(host("10.0.0.9", name: "nas"))
        #expect(try home.read() == "# The hosts set up in Swiftty.\nInclude swiftty_config\n\n" + theirs)
        #expect(try home.read("swiftty_config").hasSuffix("    Port 2222\n\nHost nas\n    HostName 10.0.0.9\n"))
        #expect(home.config.ownHosts().map(\.alias) == ["devbox", "nas"])
    }

    @Test func aHomeWithNoSshFolderGetsOne() throws {
        let home = ScratchHome()
        defer { home.remove() }
        try home.config.add(host("me@devbox"))

        #expect(try home.permissions(of: "") == 0o700)
        #expect(try home.read() == "# The hosts set up in Swiftty.\nInclude swiftty_config\n")
        #expect(try home.permissions(of: "config") == 0o600)
        #expect(home.config.hosts() == [.init(alias: "devbox", address: "devbox", isOwn: true)])
    }

    @Test func aNameSshAlreadyKnowsIsNotWrittenAgain() throws {
        let home = ScratchHome()
        defer { home.remove() }
        try home.write(theirs)

        #expect(throws: HostError.self) { try home.config.add(host("me@elsewhere", name: "vps")) }
        #expect(try home.read() == theirs)
        #expect(!FileManager.default.fileExists(atPath: home.config.ownFile))

        try home.config.add(host("me@devbox"))
        let written = try home.read("swiftty_config")
        #expect(throws: HostError.self) { try home.config.add(host("other@devbox")) }
        #expect(try home.read("swiftty_config") == written)
    }

    @Test func anIncludeThatIsAlreadyThereIsNotAddedTwice() throws {
        let home = ScratchHome()
        defer { home.remove() }
        let included = "Include ~/.ssh/swiftty_config other\n" + theirs
        try home.write(included)
        try home.config.add(host("me@devbox"))
        #expect(try home.read() == included)
        #expect(home.config.hosts().contains { $0.alias == "devbox" && $0.isOwn })
    }

    @Test func anIncludeUnderAHostDoesNotCount() throws {
        // Under a Host line, the Include holds for that host only.
        let home = ScratchHome()
        defer { home.remove() }
        try home.write("Host vps\n    Include swiftty_config\n")
        #expect(!home.config.includesOwnFile)
        try home.config.add(host("me@devbox"))
        #expect(try home.read().hasPrefix("# The hosts set up in Swiftty.\nInclude swiftty_config\n\nHost vps\n"))
    }

    @Test func aConfigThatIsALinkStaysOne() throws {
        let home = ScratchHome()
        defer { home.remove() }
        try home.write(theirs, to: "dotfiles-config")
        try FileManager.default.createSymbolicLink(atPath: home.config.file, withDestinationPath: home.config.directory + "/dotfiles-config")

        try home.config.add(host("me@devbox"))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: home.config.file) == home.config.directory + "/dotfiles-config")
        #expect(try home.read("dotfiles-config").hasSuffix(theirs))
        #expect(home.config.includesOwnFile)
    }

    @Test func aConfigThatCantBeReadIsNotWrittenOver() throws {
        let home = ScratchHome()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: home.config.file)
            home.remove()
        }
        try home.write(theirs, permissions: 0o000)
        #expect(throws: HostError.self) { try home.config.add(host("me@devbox")) }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: home.config.file)
        #expect(try home.read() == theirs)
    }

    // MARK: Deleting

    @Test func deletingTakesOnlyThatHostsEntryOutOfSwifttysFile() throws {
        let home = ScratchHome()
        defer { home.remove() }
        try home.write(theirs)
        try home.config.add(host("me@devbox:2222"))
        try home.config.add(host("10.0.0.9", name: "nas"))
        try home.config.add(host("me@last"))
        let config = try home.read()

        try home.config.delete("nas")
        #expect(try home.read("swiftty_config") == """
        # The hosts set up in Swiftty. Swiftty writes this file, and ~/.ssh/config includes it.

        Host devbox
            HostName devbox
            User me
            Port 2222

        Host last
            HostName last
            User me

        """)
        try home.config.delete("last")
        try home.config.delete("devbox")
        #expect(try home.read("swiftty_config") == "# The hosts set up in Swiftty. Swiftty writes this file, and ~/.ssh/config includes it.\n")
        #expect(home.config.ownHosts().isEmpty)

        // Their own entries are not Swiftty's to delete, and their file was never touched.
        try home.config.delete("vps")
        try home.config.delete("github.com")
        #expect(try home.read() == config)
    }
}

private extension SSHConfig.NewHost {
    func with(port: Int) -> Self {
        var copy = self
        copy.port = port
        return copy
    }
}

/// Swiftty's list of hosts against the ssh configuration: what the menus offer.
@MainActor
@Suite struct HostsTests {
    private let home = ScratchHome()
    private let settings = AppSettings(storage: MemorySettings())

    private func app() throws -> AppModel {
        try home.write("Host github.com\n    User git\n\nHost vps\n    HostName 203.0.113.7\n\nHost *\n    ServerAliveInterval 60\n")
        return AppModel(settings: settings, sshConfig: home.config)
    }

    @Test func onlyThisMacIsOfferedUntilAHostIsAdded() throws {
        defer { home.remove() }
        let app = try app()
        #expect(app.hosts.map(\.id) == [HostModel.localId])
        #expect(app.missingHosts.isEmpty)
        // What Add Host offers: the config's entries.
        #expect(app.unlistedHosts.map(\.alias) == ["github.com", "vps"])
    }

    @Test func aHostFromTheSshConfigIsAddedAndRemoved() throws {
        defer { home.remove() }
        let app = try app()
        try app.addHost("vps")

        #expect(settings.hostList == ["vps"])
        let vps = try #require(app.host(HostModel.id(of: "vps")))
        #expect(app.hosts.map(\.title) == ["This Mac", "vps"])
        #expect(vps.destination == "vps")
        #expect(vps.address == "203.0.113.7")
        #expect(!vps.entryIsSwifttys)
        #expect(app.unlistedHosts.map(\.alias) == ["github.com"])
        // Reading the list again keeps the host's model: open tabs hold on to it.
        app.refreshHosts()
        #expect(app.host(vps.id) === vps)

        #expect(throws: HostError.self) { try app.addHost("vps") }
        #expect(throws: HostError.self) { try app.addHost("nowhere") }
        #expect(settings.hostList == ["vps"])

        let config = try home.read()
        app.removeHost("vps")
        #expect(settings.hostList.isEmpty)
        #expect(app.host(vps.id) == nil)
        #expect(app.unlistedHosts.map(\.alias) == ["github.com", "vps"])
        #expect(try home.read() == config)
    }

    @Test func aNewHostIsWrittenIntoTheSshConfigAndListed() throws {
        defer { home.remove() }
        let app = try app()
        try app.addNewHost(connectTo: "me@devbox.example.com:2222", name: "devbox")

        #expect(settings.hostList == ["devbox"])
        let devbox = try #require(app.host(HostModel.id(of: "devbox")))
        #expect(devbox.address == "devbox.example.com")
        #expect(devbox.entryIsSwifttys)
        #expect(home.config.ownHosts() == [.init(alias: "devbox", address: "devbox.example.com", isOwn: true)])

        // A name the config has is not written a second time, and nothing is listed for it.
        #expect(throws: HostError.self) { try app.addNewHost(connectTo: "root@203.0.113.9", name: "vps") }
        #expect(throws: HostError.self) { try app.addNewHost(connectTo: "-oProxyCommand=evil", name: "") }
        #expect(settings.hostList == ["devbox"])
    }

    @Test func removingAHostSwifttyWroteKeepsItsEntryOrDeletesIt() throws {
        defer { home.remove() }
        let app = try app()
        try app.addNewHost(connectTo: "me@devbox", name: "")
        try app.addNewHost(connectTo: "me@nas", name: "")

        app.removeHost("devbox")
        #expect(app.hosts.map(\.title) == ["This Mac", "nas"])
        #expect(app.unlistedHosts.map(\.alias) == ["devbox", "github.com", "vps"])

        try app.removeHostAndEntry("nas")
        #expect(app.hosts.map(\.id) == [HostModel.localId])
        #expect(home.config.ownHosts().map(\.alias) == ["devbox"])
        #expect(app.unlistedHosts.map(\.alias) == ["devbox", "github.com", "vps"])
    }

    @Test func aListedHostWhoseEntryIsGoneIsKeptButNotOffered() throws {
        defer { home.remove() }
        let app = try app()
        try app.addHost("vps")
        try app.addNewHost(connectTo: "me@devbox", name: "")

        // The person rewrites their config: no vps, and no Include of Swiftty's file.
        try home.write("Host github.com\n    User git\n")
        app.refreshHosts()
        #expect(app.hosts.map(\.id) == [HostModel.localId])
        #expect(app.missingHosts == [
            .init(name: "vps", canBeIncludedAgain: false),
            .init(name: "devbox", canBeIncludedAgain: true),
        ])
        #expect(settings.hostList == ["vps", "devbox"])

        // Swiftty's file is included again: the host in it is back.
        try app.includeOwnHostsAgain()
        #expect(app.hosts.map(\.title) == ["This Mac", "devbox"])
        #expect(app.missingHosts == [.init(name: "vps", canBeIncludedAgain: false)])
        #expect(try home.read().hasSuffix("\nHost github.com\n    User git\n"))

        // The entry comes back in their file: so does the host.
        try home.write(try home.read() + "\nHost vps\n    HostName 203.0.113.7\n")
        app.refreshHosts()
        #expect(app.hosts.map(\.title) == ["This Mac", "vps", "devbox"])
        #expect(app.missingHosts.isEmpty)

        app.removeHost("vps")
        #expect(settings.hostList == ["devbox"])
    }
}

/// The host picker's rows.
@MainActor
@Suite struct HostPickerTests {
    @Test func connectOnceIsTheSecondRowAndTheFirstWhenNoHostMatches() {
        let hosts = [HostModel(), HostModel(name: "vps"), HostModel(name: "devbox")]
        #expect(HostPicker.rows(hosts).map(\.id) == ["local", "connect once", "ssh:vps", "ssh:devbox"])
        #expect(HostPicker.rows([hosts[1]]).map(\.id) == ["ssh:vps", "connect once"])
        #expect(HostPicker.rows([]).map(\.id) == ["connect once"])
    }
}
