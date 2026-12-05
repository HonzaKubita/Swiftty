import Foundation

/// A running swiftty-backend and the stream to it: on this Mac it is a child process, on a
/// server it is `ssh host swiftty-backend`. Either way the app writes frames to its
/// standard input and reads frames from its standard output.
///
/// One backend serves many tabs, each a `BackendConnection` with a number of its own on
/// the link. A server gets one link however many tabs are open on it (see `shared`), so
/// tabs there don't each take one of the few sessions an ssh server allows a connection.
///
/// Everything the backend says is handed over on the main queue, in the order it was
/// said: a reply always arrives before the output that followed it.
final class BackendLink: @unchecked Sendable {
    private let process = Process()
    private let input = Pipe()
    private let writes = DispatchQueue(label: "swiftty.backend.write")
    private var inputClosed = false   // on `writes`
    private let lock = NSCondition()
    private var queued: [(tab: UInt32, event: BackendConnection.Event)] = []
    private var queuedBytes = 0
    private var drainScheduled = false
    private var errors = Data()
    @MainActor private var tabs: [UInt32: BackendConnection] = [:]
    @MainActor private var nextTab: UInt32 = 1
    /// True once the backend is gone, or was told to go.
    @MainActor private(set) var isClosed = false
    @MainActor private var sharedKey: String?

    /// Output held for the main queue before reading pauses.
    private static let highWater = 4 << 20
    private static let ignoreBrokenPipes: Void = { signal(SIGPIPE, SIG_IGN) }()
    @MainActor private static var shared: [String: BackendLink] = [:]

    /// - Parameter environment: the backend's own environment; nil for the app's.
    init(executable: String, arguments: [String] = [], environment: [String: String]? = nil) throws {
        _ = Self.ignoreBrokenPipes
        if let environment { process.environment = environment }
        let output = Pipe(), errorOutput = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errorOutput
        process.currentDirectoryURL = URL(fileURLWithPath: NSHomeDirectory())
        try process.run()
        errorOutput.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard let self, !data.isEmpty else { handle.readabilityHandler = nil; return }
            self.lock.lock()
            self.errors = (self.errors + data).suffix(2000)
            self.lock.unlock()
        }
        let reader = Thread { [self] in read(output.fileHandleForReading) }
        reader.name = "swiftty.backend.read"
        reader.start()
    }

    /// The process the frames go through: the backend itself, or the ssh that reaches it.
    var processID: Int32 { process.processIdentifier }

    // MARK: One link per server

    /// The link to a server's backend that tabs there already use, if it is up.
    @MainActor
    static func existing(for destination: String) -> BackendLink? {
        guard let link = shared[destination], !link.isClosed else { return nil }
        return link
    }

    /// The link to a server's backend: the one its tabs already share, or a new one. The
    /// backend must be installed there and ssh's shared connection open (see `SSH`).
    @MainActor
    static func shared(for destination: String) throws -> BackendLink {
        if let link = existing(for: destination) { return link }
        let link = try BackendLink(executable: SSH.executable, arguments: SSH.backendCommand(destination))
        link.sharedKey = destination
        shared[destination] = link
        return link
    }

    @MainActor
    private func forget() {
        isClosed = true
        if let sharedKey, Self.shared[sharedKey] === self { Self.shared[sharedKey] = nil }
    }

    // MARK: Tabs

    @MainActor
    fileprivate func add(_ tab: BackendConnection) -> UInt32 {
        let number = nextTab
        nextTab += 1
        tabs[number] = tab
        return number
    }

    /// A tab is done with the link. The backend goes with its last tab.
    @MainActor
    fileprivate func remove(_ number: UInt32) {
        guard tabs.removeValue(forKey: number) != nil, tabs.isEmpty, !isClosed else { return }
        forget()
        writes.async { [self] in
            inputClosed = true
            try? input.fileHandleForWriting.close()
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) { [process] in if process.isRunning { process.terminate() } }
        }
    }

    // MARK: Reading

    private func read(_ handle: FileHandle) {
        let fd = handle.fileDescriptor
        var buffer = Data()
        var started = false
        var chunk = [UInt8](repeating: 0, count: 64 << 10)
        func number(at offset: Int) -> Int {
            buffer[(buffer.startIndex + offset)..<(buffer.startIndex + offset + 4)].reduce(0) { $0 << 8 | Int($1) }
        }
        while true {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { break }
            buffer.append(contentsOf: chunk[..<n])
            if !started {
                // Whatever a server's login files print comes before the backend's first words.
                guard let magic = buffer.range(of: Backend.magic) else {
                    if buffer.count > 1 << 20 { buffer.removeFirst(buffer.count - Backend.magic.count) }
                    continue
                }
                buffer.removeSubrange(buffer.startIndex..<magic.upperBound)
                started = true
            }
            var events: [(tab: UInt32, event: BackendConnection.Event)] = []
            var bytes = 0
            while buffer.count >= 9 {
                let start = buffer.startIndex
                let tab = UInt32(number(at: 1)), length = number(at: 5)
                guard buffer.count >= 9 + length else { break }
                let payload = Data(buffer[(start + 9)..<(start + 9 + length)])
                switch buffer[start] {
                case UInt8(ascii: "O"):
                    events.append((tab, .output(payload)))
                    bytes += length
                case UInt8(ascii: "J"):
                    if let message = try? JSONDecoder().decode(BackendMessage.self, from: payload) { events.append((tab, .message(message))) }
                case UInt8(ascii: "B") where payload.count >= 4:
                    // A stretch of a file: the id of the request that asked, then the bytes as they are.
                    var message = BackendMessage()
                    message.re = payload.prefix(4).reduce(0) { $0 << 8 | Int($1) }
                    message.result = "bytes"
                    message.bytes = payload.dropFirst(4)
                    events.append((tab, .message(message)))
                default:
                    break
                }
                buffer.removeSubrange(start..<(start + 9 + length))
            }
            if !events.isEmpty { enqueue(events, bytes: bytes) }
        }
        usleep(50_000)   // let the last of its error output arrive
        lock.lock()
        let message = String(decoding: errors, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        lock.unlock()
        enqueue([(0, .closed(message))], bytes: 0)
    }

    private func enqueue(_ events: [(tab: UInt32, event: BackendConnection.Event)], bytes: Int) {
        lock.lock()
        queued += events
        queuedBytes += bytes
        if !drainScheduled {
            drainScheduled = true
            DispatchQueue.main.async { MainActor.assumeIsolated { self.drain() } }
        }
        // The app is behind on drawing: stop reading until it has caught up, so a
        // program that prints without end can't fill memory.
        while queuedBytes > Self.highWater { lock.wait() }
        lock.unlock()
    }

    @MainActor
    private func drain() {
        lock.lock()
        let events = queued
        queued = []
        queuedBytes = 0
        drainScheduled = false
        lock.broadcast()
        lock.unlock()
        for (number, event) in events {
            if case .closed(let said) = event {
                // The backend is gone: every tab on it hears so.
                forget()
                let open = tabs.sorted { $0.key < $1.key }.map(\.value)
                tabs = [:]
                open.forEach { $0.ended(said) }
            } else {
                tabs[number]?.heard(event)
            }
        }
    }

    // MARK: Writing

    fileprivate func write(kind: Character, tab: UInt32, _ payload: Data) {
        var frame = Data([kind.asciiValue!])
        withUnsafeBytes(of: tab.bigEndian) { frame.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(payload.count).bigEndian) { frame.append(contentsOf: $0) }
        frame.append(payload)
        writes.async { [self] in
            if !inputClosed { try? input.fileHandleForWriting.write(contentsOf: frame) }
        }
    }
}

/// One tab's conversation with a backend: its folder, variables and running program live
/// there, apart from those of the other tabs on the same link.
final class BackendConnection: @unchecked Sendable {
    enum Event: Sendable {
        case message(BackendMessage)
        /// What the running program printed.
        case output(Data)
        /// The tab's backend is gone, with what it last wrote to its error output.
        case closed(String)
    }

    private let link: BackendLink
    private var tab: UInt32 = 0
    private let onEvent: @MainActor (Event) -> Void
    @MainActor private var handlers: [Int: @MainActor (BackendMessage?) -> Void] = [:]
    @MainActor private var nextID = 1
    @MainActor private(set) var isClosed = false

    /// A new tab on a backend that may serve others.
    @MainActor
    init(on link: BackendLink, onEvent: @escaping @MainActor (Event) -> Void) {
        self.link = link
        self.onEvent = onEvent
        tab = link.add(self)
        if link.isClosed {
            DispatchQueue.main.async { MainActor.assumeIsolated { link.remove(self.tab); self.ended("") } }
        }
    }

    /// A new tab on a backend of its own.
    @MainActor
    convenience init(executable: String, arguments: [String] = [], onEvent: @escaping @MainActor (Event) -> Void) throws {
        self.init(on: try BackendLink(executable: executable, arguments: arguments), onEvent: onEvent)
    }

    @MainActor
    fileprivate func heard(_ event: Event) {
        if case .message(let message) = event, let id = message.re {
            handlers.removeValue(forKey: id)?(message)
        } else {
            onEvent(event)
        }
    }

    @MainActor
    fileprivate func ended(_ said: String) {
        guard !isClosed else { return }
        isClosed = true
        let waiting = handlers
        handlers = [:]
        for (_, handler) in waiting.sorted(by: { $0.key < $1.key }) { handler(nil) }
        onEvent(.closed(said))
    }

    /// Say something that needs no answer.
    func send(_ request: BackendRequest) {
        if let data = try? JSONEncoder().encode(request) { link.write(kind: "J", tab: tab, data) }
    }

    /// Ask something. The answer comes on the main queue, in order with everything else
    /// the backend says; nil when the backend went away first.
    @MainActor
    func request(_ request: BackendRequest, reply: @escaping @MainActor (BackendMessage?) -> Void) {
        guard !isClosed else { reply(nil); return }
        var request = request
        request.id = nextID
        handlers[nextID] = reply
        nextID += 1
        send(request)
    }

    /// Ask something from anywhere and wait for the answer.
    func ask(_ request: BackendRequest) async -> BackendMessage? {
        await withCheckedContinuation { done in
            Task { @MainActor in self.request(request) { done.resume(returning: $0) } }
        }
    }

    /// Send what the user typed to the running program.
    func type(_ data: Data) {
        if !data.isEmpty { link.write(kind: "I", tab: tab, data) }
    }

    /// Hang up: the backend ends what runs in the tab. The other tabs on the link go on.
    /// `closed` follows, after whoever hung up has finished what it was doing.
    @MainActor
    func close() {
        guard !isClosed else { return }
        send(BackendRequest(op: "close"))
        link.remove(tab)
        DispatchQueue.main.async { MainActor.assumeIsolated { self.ended("") } }
    }
}
