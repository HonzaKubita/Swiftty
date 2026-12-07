import Foundation

/// A server's host key, as ssh names it when it asks whether to trust the server.
struct HostKey: Equatable, Sendable {
    /// The kind of key: "ED25519", "RSA", …
    var kind: String
    /// "SHA256:…", what the person compares with what the server's owner gave them.
    var fingerprint: String

    /// The key in ssh's question about a server it has not seen before
    /// ("… ED25519 key fingerprint is: SHA256:… Are you sure … (yes/no/[fingerprint])?").
    init?(question: String) {
        guard question.contains("(yes/no"),
              let match = question.firstMatch(of: /(\S+) key fingerprint is:? (SHA256:[A-Za-z0-9+\/=]+)/) else { return nil }
        kind = String(match.1)
        fingerprint = String(match.2)
    }

    init(kind: String, fingerprint: String) {
        self.kind = kind
        self.fingerprint = fingerprint
    }
}

/// What Swiftty answers when ssh asks it something in the person's place.
///
/// ssh asks through a program (`SSH_ASKPASS`), and that program is Swiftty itself, started
/// with these variables set: it prints one answer and ends, before anything of the app runs.
enum SSHAskpass {
    /// Set (to anything) when Swiftty is run to answer ssh.
    static let marker = "SWIFTTY_ASKPASS"
    static let passwordVariable = "SWIFTTY_ASKPASS_PASSWORD"
    /// The fingerprint of the host key the person agreed to, when they were asked.
    static let fingerprintVariable = "SWIFTTY_ASKPASS_FINGERPRINT"
    /// What starts the line that tells Swiftty which host key ssh asked about.
    static let hostKeyReport = "swiftty-host-key"

    struct Reply: Equatable {
        /// What ssh is told.
        var answer: String
        /// A line for ssh's error output, which Swiftty reads when ssh has ended.
        var report: String?
    }

    /// The answer to one question.
    ///
    /// The password goes to a question that asks for a password and to nothing else. A
    /// server ssh doesn't know is trusted only with the fingerprint the person agreed to
    /// (ssh then checks it against the key itself); without one the answer is no, and the
    /// key is reported so the person can be asked. Everything else is answered no: that
    /// ends ssh, where any other answer could have it ask again without end.
    static func reply(to question: String, environment: [String: String]) -> Reply {
        if let key = HostKey(question: question) {
            if environment[fingerprintVariable] == key.fingerprint { return Reply(answer: key.fingerprint) }
            return Reply(answer: "no", report: "\(hostKeyReport) \(key.kind) \(key.fingerprint)")
        }
        if question.trimmingCharacters(in: .whitespaces).lowercased().hasSuffix("password:"), let password = environment[passwordVariable] {
            return Reply(answer: password)
        }
        return Reply(answer: "no")
    }

    /// When this process was started by ssh to answer a question: answer it and end.
    static func answerIfAsked() {
        let environment = ProcessInfo.processInfo.environment
        guard environment[marker] != nil else { return }
        let reply = reply(to: Swift.CommandLine.arguments.dropFirst().first ?? "", environment: environment)
        if let report = reply.report { FileHandle.standardError.write(Data((report + "\n").utf8)) }
        print(reply.answer)
        exit(0)
    }
}

/// Signing in to a machine with a password the person typed into Swiftty, for the things
/// Swiftty does there itself before a tab is open.
struct PasswordSignIn: Sendable {
    /// What ssh is given to reach the machine.
    var destination: String
    var password: String
    /// The host key the person agreed to trust, when the machine was new to this Mac.
    var approved: HostKey?
    var ssh = SSH.executable
    /// The program ssh asks its questions through: Swiftty itself.
    var askpass = Bundle.main.executablePath ?? ""
    /// More options for every ssh (tests keep their own list of known hosts).
    var options: [String] = []

    enum Failure: Error, Equatable {
        /// This Mac has not seen the machine before: the person has to agree to its key.
        case unknownHost(HostKey)
        case failed(String)
    }

    /// Run a command on the machine, signed in with the password.
    /// - Parameters:
    ///   - connection: how ssh connects (a connection of its own, or one kept for tabs).
    ///   - command: the command line for the machine's login shell.
    ///   - input: a file the command reads as its input.
    func run(connection: [String], command: String, input: FileHandle? = nil) async throws(Failure) {
        let program = Process()
        program.executableURL = URL(fileURLWithPath: ssh)
        program.arguments = connection + options + [
            // Only the password: a key that happens to fit must not make it look accepted.
            "-o", "PubkeyAuthentication=no", "-o", "PreferredAuthentications=password,keyboard-interactive",
            // (The same wrong password is not tried three times.)
            "-o", "NumberOfPasswordPrompts=1", "-o", "ConnectTimeout=15",
            "--", destination, command,
        ]
        var environment = ProcessInfo.processInfo.environment
        environment["SSH_ASKPASS"] = askpass
        environment["SSH_ASKPASS_REQUIRE"] = "force"
        environment[SSHAskpass.marker] = "1"
        // (In the environment of ssh and of the answering program only: both are this
        // person's processes, and both end with the sign-in.)
        environment[SSHAskpass.passwordVariable] = password
        environment[SSHAskpass.fingerprintVariable] = approved?.fingerprint
        program.environment = environment
        program.standardInput = input ?? FileHandle.nullDevice
        program.standardOutput = FileHandle.nullDevice

        switch await SSH.finish(program) {
        case .exited(status: 0, _):
            return
        case .exited(_, let said):
            let failure = Self.failure(from: said)
            // Local Network privacy shows only as "No route to host": the system is asked.
            if case .failed = failure, await LocalNetwork.isDenied(toward: destination, ssh: ssh) {
                throw .failed(LocalNetwork.advice(for: destination))
            }
            throw failure
        case .cancelled:
            throw .failed("Signing in was cancelled.")
        case .notStarted(let why):
            throw .failed("ssh couldn't be started. (\(why))")
        }
    }

    /// What went wrong, from what ssh wrote before it ended.
    static func failure(from said: String) -> Failure {
        let lines = said.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        if let report = lines.first(where: { $0.hasPrefix(SSHAskpass.hostKeyReport + " ") }) {
            let fields = report.split(separator: " ")
            if fields.count == 3 { return .unknownHost(HostKey(kind: String(fields[1]), fingerprint: String(fields[2]))) }
        }
        if lines.contains(where: { $0.contains("Permission denied") }) {
            return .failed("The password wasn't accepted.")
        }
        // ssh's own last word (a host that can't be reached, a host key that has changed).
        return .failed(lines.last(where: { !$0.hasPrefix("Warning: Permanently added") }) ?? "ssh ended without saying why.")
    }

    /// A connection of its own, which nothing else uses and which ends with the command.
    static let ownConnection = ["-o", "ControlMaster=no", "-o", "ControlPath=none"]
}

/// Setting a machine up to be signed in to with a key: Swiftty makes a key for the host,
/// installs it there (signing in with the password once) and writes the host into the ssh
/// config with that key named.
struct KeySetup: Sendable {
    var config = SSHConfig()
    var ssh = SSH.executable
    var keygen = "/usr/bin/ssh-keygen"
    var askpass = Bundle.main.executablePath ?? ""
    /// More options for every ssh (tests keep their own list of known hosts).
    var options: [String] = []

    /// Adds the key to the machine's `authorized_keys` (once), reading it from the input.
    private static let installScript = """
    umask 077
    mkdir -p "$HOME/.ssh" || exit 1
    f="$HOME/.ssh/authorized_keys"
    k=$(cat)
    [ -n "$k" ] || exit 1
    if [ -s "$f" ]; then
      grep -qxF "$k" "$f" && exit 0
      [ -z "$(tail -c 1 "$f")" ] || echo >> "$f" || exit 1
    fi
    printf '%s\\n' "$k" >> "$f"
    """

    /// - Returns: the host as it was written into the ssh config, with its key.
    func run(_ host: SSHConfig.NewHost, password: String, approved: HostKey?) async throws(PasswordSignIn.Failure) -> SSHConfig.NewHost {
        guard !config.knows(host.alias) else {
            throw .failed("Your ssh config already has a host named “\(host.alias)”. Choose it from the list, or give this one another name.")
        }
        let key = config.keyPath(for: host.alias)
        let files = FileManager.default
        guard !files.fileExists(atPath: key), !files.fileExists(atPath: key + ".pub") else {
            throw .failed("There is already a key at \(SSHConfig.keyReference(for: host.alias)). Move it away, or give this host another name.")
        }
        do {
            try config.createDirectory()
        } catch {
            throw .failed("The folder ~/.ssh couldn't be made. (\(error.localizedDescription))")
        }

        let made = Process()
        made.executableURL = URL(fileURLWithPath: keygen)
        // (No passphrase: the key is for this one host, and tabs sign in with it unasked.)
        made.arguments = ["-q", "-t", "ed25519", "-N", "", "-C", "swiftty:" + host.alias, "-f", key]
        made.standardInput = FileHandle.nullDevice
        made.standardOutput = FileHandle.nullDevice
        guard case .exited(status: 0, _) = await SSH.finish(made) else {
            removeKey(at: key)
            throw .failed("A key couldn't be made at \(SSHConfig.keyReference(for: host.alias)).")
        }

        do {
            return try await install(key, for: host, password: password, approved: approved)
        } catch {
            removeKey(at: key)
            throw error
        }
    }

    /// The key goes onto the machine, signed in with the password; then the host goes into
    /// the ssh config, with the key named.
    private func install(_ key: String, for host: SSHConfig.NewHost, password: String, approved: HostKey?) async throws(PasswordSignIn.Failure) -> SSHConfig.NewHost {
        guard let publicKey = FileHandle(forReadingAtPath: key + ".pub") else { throw .failed("The new key couldn't be read.") }
        let signIn = PasswordSignIn(destination: host.destination, password: password, approved: approved,
                                    ssh: ssh, askpass: askpass, options: options)
        try await signIn.run(connection: PasswordSignIn.ownConnection, command: SSH.remoteCommand(Self.installScript), input: publicKey)
        // It has to open the door by itself, before anything says it does.
        try await checkKey(key, opens: host.destination)

        var written = host
        written.identityFile = SSHConfig.keyReference(for: host.alias)
        do {
            try config.add(written)
        } catch {
            throw .failed(error.message)
        }
        return written
    }

    /// Sign in with the key and nothing else.
    private func checkKey(_ key: String, opens destination: String) async throws(PasswordSignIn.Failure) {
        let check = Process()
        check.executableURL = URL(fileURLWithPath: ssh)
        check.arguments = PasswordSignIn.ownConnection + options + [
            "-o", "BatchMode=yes", "-o", "PreferredAuthentications=publickey", "-o", "IdentitiesOnly=yes", "-i", key,
            "-o", "ConnectTimeout=15", "--", destination, "true",
        ]
        check.standardInput = FileHandle.nullDevice
        check.standardOutput = FileHandle.nullDevice
        switch await SSH.finish(check) {
        case .exited(status: 0, _):
            return
        case .exited(_, let said):
            let why = said.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
            throw .failed("The key was installed, but the host doesn't let it in" + (why.isEmpty ? "." : ": " + why))
        case .cancelled:
            throw .failed("Setting the host up was cancelled.")
        case .notStarted(let why):
            throw .failed("ssh couldn't be started. (\(why))")
        }
    }

    private func removeKey(at path: String) {
        try? FileManager.default.removeItem(atPath: path)
        try? FileManager.default.removeItem(atPath: path + ".pub")
    }
}
