import Foundation
import Network
import os

/// macOS's Local Network privacy: an app reaches machines on the local network only once
/// the person allows it, and ssh started by Swiftty counts as Swiftty. Until then ssh only
/// says "No route to host", which doesn't tell the person what to do, so when ssh couldn't
/// connect Swiftty asks the system whether this was the reason.
enum LocalNetwork {
    /// Where ssh connects for a destination, as `ssh -G` works it out from the ssh config.
    struct Target: Equatable {
        var host: String
        var port: UInt16
    }

    /// True when macOS keeps Swiftty from reaching the machine ssh connects to for `destination`.
    /// - Parameter ssh: the ssh that works out where that is (the one that couldn't connect).
    static func isDenied(toward destination: String, ssh: String = SSH.executable) async -> Bool {
        guard let target = await target(of: destination, ssh: ssh) else { return false }
        return await isDenied(toward: target)
    }

    /// What to tell the person when it is.
    static func advice(for hostName: String) -> String {
        "macOS doesn't let Swiftty reach machines on your local network, so \(hostName) couldn't be reached. "
            + "Allow Swiftty in System Settings › Privacy & Security › Local Network, then try again."
    }

    // MARK: Where ssh connects

    private static func target(of destination: String, ssh: String) async -> Target? {
        let program = Process()
        program.executableURL = URL(fileURLWithPath: ssh)
        program.arguments = ["-G", "--", destination]
        program.standardInput = FileHandle.nullDevice
        let output = Pipe()
        program.standardOutput = output
        // Read as it comes, while `finish` waits for the end.
        let reading = Task {
            var data = Data()
            for try await byte in output.fileHandleForReading.bytes { data.append(byte) }
            return data
        }
        guard case .exited(status: 0, _) = await SSH.finish(program) else {
            reading.cancel()
            return nil
        }
        guard let data = try? await reading.value else { return nil }
        return target(inConfig: String(decoding: data, as: UTF8.self))
    }

    /// The host and port in what `ssh -G` printed. Nil when ssh reaches the machine through
    /// another (a jump host, a proxy command): what this Mac connects to is not that machine.
    static func target(inConfig text: String) -> Target? {
        var options: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: " ", maxSplits: 1)
            if parts.count == 2 { options[parts[0].lowercased()] = String(parts[1]) }
        }
        for proxy in ["proxyjump", "proxycommand"] {
            if let value = options[proxy], value != "none" { return nil }
        }
        guard let host = options["hostname"], !host.isEmpty,
              let port = options["port"].flatMap(UInt16.init) else { return nil }
        return Target(host: host, port: port)
    }

    // MARK: Asking the system

    /// How long the system is given to say how a connection to the machine goes.
    private static let patience = DispatchTimeInterval.seconds(5)

    /// Start a connection to the machine and see how the system takes it: a connection that
    /// Local Network privacy stops waits with that as the reason (TN3179). It is cancelled as
    /// soon as that is known; nothing is sent over it.
    private static func isDenied(toward target: Target) async -> Bool {
        guard let port = NWEndpoint.Port(rawValue: target.port) else { return false }
        let connection = NWConnection(host: NWEndpoint.Host(target.host), port: port, using: .tcp)
        let queue = DispatchQueue(label: "swiftty.local-network")
        return await withCheckedContinuation { (answer: CheckedContinuation<Bool, Never>) in
            let answered = OSAllocatedUnfairLock(initialState: false)
            @Sendable func say(_ denied: Bool) {
                guard answered.withLock({ done in defer { done = true }; return !done }) else { return }
                connection.cancel()
                answer.resume(returning: denied)
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .waiting, .failed:
                    say(connection.currentPath?.unsatisfiedReason == .localNetworkDenied)
                case .ready, .cancelled:
                    say(false)
                default:
                    break
                }
            }
            connection.start(queue: queue)
            // A machine that doesn't answer at all: nothing more can be told.
            queue.asyncAfter(deadline: .now() + patience) { say(false) }
        }
    }
}
