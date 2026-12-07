import AppKit
import Network
import Observation
import SwiftUI

/// A port of a tab's server, reachable on this Mac: Swiftty listens on a port here, and
/// every connection it accepts becomes a connection the server's backend makes to the
/// port there, the bytes going over the tab's own connection to the backend (see
/// backend/forward.go). ssh is what that connection runs over, and has no part in the
/// forwarding itself.
///
/// It is its pane's: a chip on the shelf while it is up, and gone with the tab.
@MainActor
@Observable
final class PortForward: Identifiable {
    let id = UUID()
    /// What the server connects to: a name or address as the server sees it, and a port.
    let host: String
    let port: Int
    /// The port on this Mac, once Swiftty listens.
    private(set) var localPort: Int?
    /// How many connections go through it now.
    private(set) var connections = 0
    /// Why the last connection couldn't be made on the server (nothing listens there, say).
    private(set) var problem: String?

    @ObservationIgnored private let backend: BackendConnection
    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private var open: [ObjectIdentifier: ForwardedConnection] = [:]

    /// The server's port, as a link names it.
    var target: String { (host.contains(":") ? "[\(host)]" : host) + ":\(port)" }

    /// - Parameter backend: the tab's connection to the server's backend, which the
    ///   forwarded connections are made beside.
    init(host: String, port: Int, through backend: BackendConnection) {
        self.host = host
        self.port = port
        self.backend = backend
    }

    /// Whether a link's address is what this forwards.
    func carries(_ url: URL) -> Bool {
        guard let target = Self.target(of: url) else { return false }
        return target.host == host && target.port == port
    }

    /// The host and port a link names; nil when it names none that can be forwarded.
    ///
    /// An https link to another machine by name is not forwarded: through a forward the
    /// browser asks for "localhost", and the certificate it is shown is that machine's, so
    /// it refuses (as it would through `ssh -L`). One to the server itself is: there the
    /// certificate is for "localhost" to begin with.
    nonisolated static func target(of url: URL) -> (host: String, port: Int)? {
        guard let host = url.host(percentEncoded: false), !host.isEmpty else { return nil }
        if url.scheme?.lowercased() == "https", !isLoopback(url) { return nil }
        let standard = ["http": 80, "https": 443]
        guard let port = url.port ?? standard[url.scheme?.lowercased() ?? ""] else { return nil }
        // The machine itself has many names in links ("127.0.0.1", "[::1]", and "0.0.0.0" as
        // servers say where they listen): they are one place, so one forward serves them all.
        return (isLoopback(url) ? "localhost" : host, port)
    }

    /// Whether a link's address is the machine itself, whichever machine opens it.
    nonisolated static func isLoopback(_ url: URL) -> Bool {
        guard let host = url.host(percentEncoded: false)?.lowercased() else { return false }
        return host == "localhost" || host.hasSuffix(".localhost") || host == "::1" || host == "::" || host == "0.0.0.0" || host.hasPrefix("127.")
    }

    /// A link to the server's port, as this Mac reaches it through the forward.
    func local(_ url: URL) -> URL? {
        guard let localPort, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        parts.host = "localhost"
        parts.port = localPort
        return parts.url
    }

    /// Start listening on this Mac: on the same port as the server's when it is free here
    /// (what runs there often expects to be asked for by that port), else on any.
    /// - Returns: false when this Mac had no port to listen on.
    func start() async -> Bool {
        for wanted in [NWEndpoint.Port(rawValue: UInt16(clamping: port)), .any].compactMap({ $0 }) {
            if let listener = await Self.listen(on: wanted, accept: { [weak self] in self?.accepted($0) }) {
                self.listener = listener
                localPort = listener.port.map { Int($0.rawValue) }
                return localPort != nil
            }
        }
        return false
    }

    /// A listener on a port of this Mac that only this Mac can reach; nil when the port can't be had.
    private static func listen(on port: NWEndpoint.Port, accept: @escaping @MainActor (NWConnection) -> Void) async -> NWListener? {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)
        guard let listener = try? NWListener(using: parameters) else { return nil }
        listener.newConnectionHandler = { connection in MainActor.assumeIsolated { accept(connection) } }
        return await withCheckedContinuation { answered in
            // (The state changes more than once; the question is answered at the first that says.)
            var waiting: CheckedContinuation<NWListener?, Never>? = answered
            listener.stateUpdateHandler = { state in
                MainActor.assumeIsolated {
                    switch state {
                    case .ready:
                        waiting?.resume(returning: listener)
                        waiting = nil
                    case .failed, .cancelled:
                        listener.cancel()
                        waiting?.resume(returning: nil)
                        waiting = nil
                    default:
                        break
                    }
                }
            }
            listener.start(queue: .main)
        }
    }

    private func accepted(_ local: NWConnection) {
        let connection = ForwardedConnection(local, to: host, port: port, through: backend) { [weak self] connection, problem in
            guard let self else { return }
            self.open[ObjectIdentifier(connection)] = nil
            self.connections = self.open.count
            if let problem { self.problem = problem }
        }
        open[ObjectIdentifier(connection)] = connection
        connections = open.count
        problem = nil
    }

    /// Stop listening, and end the connections that go through.
    func stop() {
        listener?.cancel()
        listener = nil
        localPort = nil
        for connection in open.values { connection.end() }
        open = [:]
        connections = 0
    }
}

/// One connection through a forward: a program on this Mac at one end (a browser, say),
/// the server's port at the other, and each one's bytes handed to the other.
///
/// Neither end is read faster than the other takes: the next piece is read from this
/// Mac's end when the server's has taken enough of the last ones, and the backend is told
/// how much of what it sent has been passed on here (it reads no further ahead than that).
@MainActor
private final class ForwardedConnection {
    private let local: NWConnection
    private var remote: BackendConnection?
    private let ended: @MainActor (ForwardedConnection, String?) -> Void
    /// Sent to the server's end and not yet taken there.
    private var ahead = 0
    /// Reading this Mac's end waits for the server's to take what it was sent.
    private var readingWaits = false
    private var localDone = false, remoteDone = false, isOver = false

    /// How much is read from this Mac's end at a time.
    private static let piece = 64 << 10
    /// How far this Mac's end may run ahead of the server's.
    private static let window = 1 << 20

    init(_ local: NWConnection, to host: String, port: Int, through backend: BackendConnection,
         ended: @escaping @MainActor (ForwardedConnection, String?) -> Void) {
        self.local = local
        self.ended = ended
        local.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                if case .failed = state { self?.end() }
            }
        }
        local.start(queue: .main)
        remote = backend.dial(host: host, port: port, onEvent: { [weak self] in self?.heard($0) }) { [weak self] problem in
            guard let self, !self.isOver else { return }
            if let problem { self.end(problem) } else { self.read() }
        }
    }

    /// Take the next piece from this Mac's end, for the server's.
    private func read() {
        local.receive(minimumIncompleteLength: 1, maximumLength: Self.piece) { [weak self] data, _, isComplete, error in
            MainActor.assumeIsolated {
                guard let self, !self.isOver else { return }
                if let data, !data.isEmpty {
                    self.remote?.type(data)
                    self.ahead += data.count
                }
                if error != nil {
                    self.end()
                } else if isComplete {
                    // This end has no more to send; the server's may still answer.
                    self.remote?.send(BackendRequest(op: "eof"))
                    self.localDone = true
                    self.endIfDone()
                } else if self.ahead > Self.window {
                    self.readingWaits = true
                } else {
                    self.read()
                }
            }
        }
    }

    private func heard(_ event: BackendConnection.Event) {
        guard !isOver else { return }
        switch event {
        case .output(let data):
            let size = data.count
            local.send(content: data, completion: .contentProcessed { [weak self] error in
                MainActor.assumeIsolated {
                    guard let self, !self.isOver else { return }
                    if error != nil { self.end() } else { self.remote?.send(BackendRequest(op: "took", limit: size)) }
                }
            })
        case .message(let message):
            switch message.ev {
            case "took":
                ahead -= Int(message.size ?? 0)
                if readingWaits, ahead <= Self.window {
                    readingWaits = false
                    read()
                }
            case "eof":
                // The server's end has no more to send: this Mac's end is told.
                local.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, !self.isOver else { return }
                        self.remoteDone = true
                        self.endIfDone()
                    }
                })
            case "closed":
                end()
            default:
                break
            }
        case .closed:
            remote = nil
            end()
        }
    }

    private func endIfDone() {
        if localDone, remoteDone { end() }
    }

    /// Both ends are closed. `problem` is why, when the server's end could not be made.
    func end(_ problem: String? = nil) {
        guard !isOver else { return }
        isOver = true
        local.cancel()
        remote?.close()
        remote = nil
        ended(self, problem)
    }
}

// MARK: - Views

/// A forward's chip on the shelf: the server's port, and a click for what can be done with it.
struct ForwardChip: View {
    let pane: PaneModel
    let forward: PortForward
    @State private var showing = false

    var body: some View {
        Button { showing = true } label: {
            HStack(spacing: 6) {
                Image(systemName: "arrow.left.arrow.right")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(forward.problem == nil ? AnyShapeStyle(.tint) : AnyShapeStyle(.orange))
                Text(verbatim: forward.target)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .lineLimit(1)
            }
            .fixedSize()
            .padding(.horizontal, 10).padding(.vertical, 5)
            .glassEffect(.regular.interactive(), in: .capsule)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .help("\(forward.target) on \(pane.machineName) is reachable on this Mac")
        .contextMenu { MenuEntries(entries: pane.menu(for: forward)) }
        .popover(isPresented: $showing, arrowEdge: .top) {
            ForwardDetails(pane: pane, forward: forward)
        }
    }
}

/// What a forward is, said in full, with its buttons.
private struct ForwardDetails: View {
    let pane: PaneModel
    let forward: PortForward
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: "\(forward.target) on \(pane.machineName)")
                .font(.system(size: 13, weight: .semibold))
            if let port = forward.localPort {
                Label {
                    Text(verbatim: "localhost:\(port) on this Mac")
                        .font(.system(size: 12, design: .monospaced))
                        .textSelection(.enabled)
                } icon: {
                    Image(systemName: "arrow.turn.down.right")
                }
                .foregroundStyle(.secondary)
            }
            Text(forward.connections == 1 ? "1 connection open" : "\(forward.connections) connections open")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let problem = forward.problem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .lineLimit(3)
            }
            HStack {
                Button {
                    dismiss()
                    pane.openInBrowser(forward)
                } label: { Label("Open", systemImage: "safari") }
                Button {
                    dismiss()
                    pane.stop(forward)
                } label: { Label("Stop Forwarding", systemImage: "xmark") }
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .labelStyle(.titleAndIcon)
        }
        .padding(14)
        .frame(minWidth: 260, alignment: .leading)
    }
}

// MARK: - Links

/// What a view that shows output does with the links in it: its pane decides.
struct LinkActions {
    /// A link was clicked.
    var open: @MainActor (URL) -> Void
    /// What a right click on a link offers, before the rest of the menu.
    var menu: @MainActor (URL) -> [MenuEntry]
}

/// The question a click on a link asks when the link names the server itself.
struct LinkQuestion: Identifiable {
    let id = UUID()
    var url: URL
    var target: String
}

extension PaneModel {
    /// What the pane's views do with links in output.
    /// - Parameter ownsOpenAndCopy: the view's own menu has nothing for a link (the
    ///   terminal's; a text view's already opens and copies one).
    func linkActions(ownsOpenAndCopy: Bool) -> LinkActions {
        LinkActions(open: { [weak self] in self?.clicked($0) },
                    menu: { [weak self] in self?.menu(forLink: $0, withOpenAndCopy: !ownsOpenAndCopy) ?? [] })
    }

    /// A link in the output was clicked. On this Mac it opens as it is. On a server, so
    /// does one to anywhere else; one that names the server itself ("localhost") means
    /// nothing to this Mac's browser, so it opens through a forward: the one that is up
    /// for it, or a new one the user is asked about first.
    func clicked(_ link: URL) {
        guard isRemote, PortForward.isLoopback(link), let target = PortForward.target(of: link) else {
            NSWorkspace.shared.open(link)
            return
        }
        if let forward = forwards.first(where: { $0.carries(link) }) {
            NSWorkspace.shared.open(forward.local(link) ?? link)
        } else {
            linkQuestion = LinkQuestion(url: link, target: (target.host.contains(":") ? "[\(target.host)]" : target.host) + ":\(target.port)")
        }
    }

    /// What a right click on a link offers. Nothing of its own on this Mac; on a server,
    /// opening the link through the server, whatever it names.
    func menu(forLink link: URL, withOpenAndCopy: Bool) -> [MenuEntry] {
        guard isRemote else { return [] }
        // (Not for a link that can't be reached that way: see `PortForward.target`.)
        let through: [MenuEntry] = PortForward.target(of: link) == nil ? [] : [
            .item("Open Link Through \(machineName)", symbol: "arrow.left.arrow.right") { [weak self] in self?.openForwarded(link) },
        ]
        guard withOpenAndCopy else { return through }
        return [.item("Open Link", symbol: "safari") { NSWorkspace.shared.open(link) }] + through + [
            .item("Copy Link", symbol: "link") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(link.absoluteString, forType: .string)
            },
        ]
    }

    /// What a right click on a forward's chip offers.
    func menu(for forward: PortForward) -> [MenuEntry] {
        [
            .item("Open in Browser", symbol: "safari") { [weak self] in self?.openInBrowser(forward) },
            .item("Copy Address on This Mac", symbol: "doc.on.doc", isEnabled: forward.localPort != nil) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString("localhost:\(forward.localPort ?? 0)", forType: .string)
            },
            .divider,
            .item("Stop Forwarding", symbol: "xmark") { [weak self] in self?.stop(forward) },
        ]
    }

    /// Open the start of what a forward reaches.
    func openInBrowser(_ forward: PortForward) {
        guard let port = forward.localPort, let url = URL(string: "http://localhost:\(port)/") else { return }
        NSWorkspace.shared.open(url)
    }
}
