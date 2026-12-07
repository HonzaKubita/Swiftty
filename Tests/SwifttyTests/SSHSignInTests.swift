import Foundation
import Testing
@testable import Swiftty

/// What Swiftty answers when ssh asks it something in the person's place.
@Suite struct SSHAskpassTests {
    /// ssh's question about a server it has not seen (OpenSSH 10's wording).
    private let unknownHost = """
    The authenticity of host 'devbox (203.0.113.7)' can't be established.
    ED25519 key fingerprint is: SHA256:VAcsE5IKF81mJOid6EU35EZw9cmcec7XwnrgIZuSYMk
    This key is not known by any other names.
    Are you sure you want to continue connecting (yes/no/[fingerprint])? 
    """
    private let fingerprint = "SHA256:VAcsE5IKF81mJOid6EU35EZw9cmcec7XwnrgIZuSYMk"

    private func reply(_ question: String, password: String? = "hunter2", approved: String? = nil) -> SSHAskpass.Reply {
        var environment: [String: String] = [:]
        environment[SSHAskpass.passwordVariable] = password
        environment[SSHAskpass.fingerprintVariable] = approved
        return SSHAskpass.reply(to: question, environment: environment)
    }

    @Test func theHostKeyIsReadFromSshsQuestion() {
        #expect(HostKey(question: unknownHost) == HostKey(kind: "ED25519", fingerprint: fingerprint))
        // Older versions say it without the colon.
        #expect(HostKey(question: "RSA key fingerprint is SHA256:abc+/9.\nAre you sure you want to continue connecting (yes/no)? ")
                == HostKey(kind: "RSA", fingerprint: "SHA256:abc+/9"))
        #expect(HostKey(question: "me@devbox's password: ") == nil)
        #expect(HostKey(question: "ED25519 key fingerprint is SHA256:abc") == nil)
    }

    @Test func thePasswordGoesOnlyToAQuestionForAPassword() {
        #expect(reply("me@devbox's password: ") == .init(answer: "hunter2"))
        #expect(reply("(me@devbox) Password:") == .init(answer: "hunter2"))
        // Not to a question about trust, not to ssh asking again, not to anything unknown.
        #expect(reply(unknownHost).answer == "no")
        #expect(reply("Please type 'yes', 'no' or the fingerprint: ") == .init(answer: "no"))
        #expect(reply("Enter passphrase for key '/Users/me/.ssh/id_ed25519': ") == .init(answer: "no"))
        #expect(reply("") == .init(answer: "no"))
        #expect(reply("me@devbox's password: ", password: nil) == .init(answer: "no"))
    }

    @Test func anUnknownHostIsTrustedOnlyWithTheFingerprintThePersonAgreedTo() {
        // Not asked yet: no, and the key is reported for the person to see.
        #expect(reply(unknownHost) == .init(answer: "no", report: "swiftty-host-key ED25519 \(fingerprint)"))
        // Agreed to: ssh is given the fingerprint, which it checks against the key itself.
        #expect(reply(unknownHost, approved: fingerprint) == .init(answer: fingerprint))
        // Another key than the one agreed to (the server changed in between): no.
        #expect(reply(unknownHost, approved: "SHA256:other").answer == "no")
    }

    @Test func whatSshSaidBecomesWhatWentWrong() {
        #expect(PasswordSignIn.failure(from: "swiftty-host-key ED25519 \(fingerprint)\nHost key verification failed.")
                == .unknownHost(HostKey(kind: "ED25519", fingerprint: fingerprint)))
        #expect(PasswordSignIn.failure(from: "Warning: Permanently added 'devbox' (ED25519) to the list of known hosts.\nme@devbox: Permission denied (publickey,password).")
                == .failed("The password wasn't accepted."))
        #expect(PasswordSignIn.failure(from: "ssh: connect to host devbox port 22: Connection refused")
                == .failed("ssh: connect to host devbox port 22: Connection refused"))
        #expect(PasswordSignIn.failure(from: "") == .failed("ssh ended without saying why."))
    }
}

/// (A class, for asking which bundle the tests are in.)
private final class InTheTestBundle {}

/// Setting a host up with a key, against a stand-in for ssh (and, when asked for, a real server).
@Suite struct KeySetupTests {
    /// Swiftty's own program, built beside the tests: what ssh asks its questions through.
    private var swiftty: String {
        Bundle(for: InTheTestBundle.self).bundleURL.deletingLastPathComponent().appendingPathComponent("Swiftty").path
    }

    /// A stand-in for ssh, as far as setting a host up goes: a server with one host key and
    /// one password, which asks as ssh asks, keeps what it is sent as `authorized_keys`, and
    /// lets a key in when its public half is in there.
    private func standIn(in home: ScratchHome, password: String) throws -> String {
        let server = home.config.home + "/server"
        try FileManager.default.createDirectory(atPath: server, withIntermediateDirectories: true)
        let script = """
        #!/bin/sh
        server='\(server)'
        # Where it connects (what `ssh -G` says) is nothing this stand-in knows.
        [ "$1" = -G ] && exit 255
        echo "$*" >> "$server/calls"
        key=
        while [ $# -gt 2 ]; do
          [ "$1" = -i ] && key=$2
          shift
        done
        if [ -n "$key" ]; then
          grep -qxF "$(cat "$key.pub")" "$server/authorized_keys" 2>/dev/null && exit 0
          echo "Permission denied (publickey)." >&2
          exit 255
        fi
        if [ ! -e "$server/known" ]; then
          said=$("$SSH_ASKPASS" "The authenticity of host 'devbox' can't be established.
        ED25519 key fingerprint is: SHA256:standin
        Are you sure you want to continue connecting (yes/no/[fingerprint])? ")
          if [ "$said" != SHA256:standin ]; then
            echo "Host key verification failed." >&2
            exit 255
          fi
          touch "$server/known"
          echo "Warning: Permanently added 'devbox' (ED25519) to the list of known hosts." >&2
        fi
        said=$("$SSH_ASKPASS" "me@devbox's password: ")
        if [ "$said" != '\(password)' ]; then
          echo "me@devbox: Permission denied (publickey,password)." >&2
          exit 255
        fi
        cat >> "$server/authorized_keys"
        """
        let path = home.config.home + "/ssh-stand-in"
        try Data(script.utf8).write(to: URL(fileURLWithPath: path))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        return path
    }

    private let key = HostKey(kind: "ED25519", fingerprint: "SHA256:standin")

    @Test func aHostWithOnlyAPasswordGetsAKeyAndAnEntry() async throws {
        let home = ScratchHome()
        defer { home.remove() }
        try home.write("Host *\n    ServerAliveInterval 60\n")
        let setup = KeySetup(config: home.config, ssh: try standIn(in: home, password: "hunter2"), askpass: swiftty)
        let host = try SSHConfig.NewHost(connectTo: "me@devbox.example.com:2222", name: "devbox")
        let keyPath = home.config.directory + "/swiftty_devbox"

        // The server is new to this Mac: nothing is done until the person has seen its key.
        await #expect(throws: PasswordSignIn.Failure.unknownHost(key)) {
            try await setup.run(host, password: "hunter2", approved: nil)
        }
        #expect(!FileManager.default.fileExists(atPath: keyPath))
        #expect(home.config.hosts().isEmpty)

        // A wrong password: nothing is left behind either.
        await #expect(throws: PasswordSignIn.Failure.failed("The password wasn't accepted.")) {
            try await setup.run(host, password: "wrong", approved: key)
        }
        #expect(!FileManager.default.fileExists(atPath: keyPath))
        #expect(!FileManager.default.fileExists(atPath: keyPath + ".pub"))
        #expect(!FileManager.default.fileExists(atPath: home.config.ownFile))

        let written = try await setup.run(host, password: "hunter2", approved: key)
        #expect(written.identityFile == "~/.ssh/swiftty_devbox")
        #expect(try home.permissions(of: "swiftty_devbox") == 0o600)
        // The server has the public half, and the entry names the key.
        let publicKey = try home.read("swiftty_devbox.pub")
        #expect(publicKey.hasPrefix("ssh-ed25519 ") && publicKey.hasSuffix(" swiftty:devbox\n"))
        #expect(try String(contentsOfFile: home.config.home + "/server/authorized_keys", encoding: .utf8) == publicKey)
        #expect(try home.read("swiftty_config").hasSuffix("""
        Host devbox
            HostName devbox.example.com
            User me
            Port 2222
            IdentityFile ~/.ssh/swiftty_devbox
            IdentitiesOnly yes

        """))
        #expect(home.config.hosts().first == .init(alias: "devbox", address: "devbox.example.com", isOwn: true))
        // It was reached at the address that was typed, with the password and then with the key.
        let calls = try String(contentsOfFile: home.config.home + "/server/calls", encoding: .utf8).split(separator: "\n")
        #expect(calls.allSatisfy { $0.contains("-- ssh://me@devbox.example.com:2222 ") })
        #expect(calls.last?.contains("-i \(keyPath) ") == true)

        // The same name again: refused before anything is made.
        await #expect(throws: PasswordSignIn.Failure.self) { try await setup.run(host, password: "hunter2", approved: key) }

        // Deleting the entry takes the key with it.
        try home.config.delete("devbox")
        #expect(!FileManager.default.fileExists(atPath: keyPath))
        #expect(!FileManager.default.fileExists(atPath: keyPath + ".pub"))
        #expect(home.config.hosts().isEmpty)
    }

    @Test func aKeyThatIsAlreadyThereIsNotWrittenOver() async throws {
        let home = ScratchHome()
        defer { home.remove() }
        try home.write("their key", to: "swiftty_devbox")
        let setup = KeySetup(config: home.config, ssh: try standIn(in: home, password: "hunter2"), askpass: swiftty)
        await #expect(throws: PasswordSignIn.Failure.self) {
            try await setup.run(try SSHConfig.NewHost(connectTo: "me@devbox", name: ""), password: "hunter2", approved: key)
        }
        #expect(try home.read("swiftty_devbox") == "their key")
    }

    @Test func deletingAnEntryLeavesAKeyItDoesNotName() throws {
        let home = ScratchHome()
        defer { home.remove() }
        try home.config.add(try SSHConfig.NewHost(connectTo: "me@devbox", name: ""))
        try home.write("a key of theirs", to: "swiftty_devbox")
        try home.config.delete("devbox")
        #expect(try home.read("swiftty_devbox") == "a key of theirs")
    }

    @Test func aNewHostIsReachedAsItWasTyped() throws {
        #expect(try SSHConfig.NewHost(connectTo: "devbox", name: "").destination == "devbox")
        #expect(try SSHConfig.NewHost(connectTo: "me@devbox", name: "box").destination == "me@devbox")
        #expect(try SSHConfig.NewHost(connectTo: "me@devbox:2222", name: "").destination == "ssh://me@devbox:2222")
        #expect(try SSHConfig.NewHost(connectTo: "[2001:db8::1]:2222", name: "six").destination == "ssh://[2001:db8::1]:2222")
    }

    /// The whole of it against a real server, when one is named: SWIFTTY_TEST_SSH_HOST
    /// (user@host of an account that signs in with a password) and SWIFTTY_TEST_SSH_PASSWORD.
    /// The config and the key are written in a scratch home; the server's key is kept in a
    /// list of known hosts there too, so the question about it is part of the test.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SWIFTTY_TEST_SSH_HOST"] != nil))
    func aRealServerIsSetUpWithAKey() async throws {
        let environment = ProcessInfo.processInfo.environment
        let address = try #require(environment["SWIFTTY_TEST_SSH_HOST"])
        let password = try #require(environment["SWIFTTY_TEST_SSH_PASSWORD"])
        let home = ScratchHome()
        defer { home.remove() }
        try FileManager.default.createDirectory(atPath: home.config.home, withIntermediateDirectories: true)
        let options = ["-o", "UserKnownHostsFile=\(home.config.home)/known_hosts"]
        let setup = KeySetup(config: home.config, askpass: swiftty, options: options)
        let host = try SSHConfig.NewHost(connectTo: address, name: "swiftty-test")

        var asked: HostKey?
        do {
            _ = try await setup.run(host, password: password, approved: nil)
        } catch PasswordSignIn.Failure.unknownHost(let key) {
            asked = key
        }
        let key = try #require(asked)
        #expect(key.fingerprint.hasPrefix("SHA256:"))

        await #expect(throws: PasswordSignIn.Failure.failed("The password wasn't accepted.")) {
            try await setup.run(host, password: password + "x", approved: key)
        }
        #expect(!FileManager.default.fileExists(atPath: home.config.keyPath(for: "swiftty-test")))

        let written = try await setup.run(host, password: password, approved: key)
        #expect(home.config.hosts() == [.init(alias: "swiftty-test", address: written.hostName, isOwn: true)])

        // The password signs in for a visit too, over a connection of its own.
        try await PasswordSignIn(destination: host.destination, password: password, approved: nil, askpass: swiftty, options: options)
            .run(connection: PasswordSignIn.ownConnection, command: "true")
    }
}
