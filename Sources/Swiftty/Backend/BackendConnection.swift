import Foundation
import os

/// A running swiftty-backend and the stream to it: on this Mac it is a child process, on a
/// server it is `ssh host swiftty-backend`. Either way the app writes frames to its
/// standard input and reads frames from its standard output.
///
/// One backend serves many tabs, each a `BackendConnection` with a number of its own on
/// the link. A server gets one link however many tabs are open on it (see `shared`), so
/// tabs there don't each take one of the few sessions an ssh server allows a connection.
///
/// Everything the backend says is handed over on the main queue, in the order it was
/// said: a reply always arrives before the output that followed it. A tab's `closed`
/// takes its turn in the same queue.
///
/// `@unchecked Sendable`, because the compiler can't see who keeps what: the process, its
/// input pipe and `patience` never change; `inputClosed` is only touched on `writes`;
/// `errors`, `errorSource`, `hasExited` and `forcing` only on `ending`; what waits for the
/// main queue only under `lock`; the tabs, `isClosed` and `sharedKey` only on the main actor.
final class BackendLink: @unchecked Sendable {
    /// How long a backend is given to end by itself.
    struct Patience: Sendable {
        /// From when nothing more is wanted of it (its input closes) until it is told to go (SIGTERM).
        var beforeTerminating = DispatchTimeInterval.seconds(3)
        /// From then until it is made to (SIGKILL).
        var beforeKilling = DispatchTimeInterval.seconds(2)
    }

    /// The kinds of frame a backend sends.
    private enum Kind: Character {
        case output = "O"
        case json = "J"
        /// A stretch of a file: the id of the request that asked (4 bytes), then the bytes as they are.
        case bytes = "B"
    }

    /// Something that waits to be handed over on the main queue.
    private enum Item: Sendable {
        /// The backend said something to a tab.
        case event(tab: UInt32, BackendConnection.Event)
        /// An answer that couldn't be read: whoever asked hears nil.
        case unreadableReply(tab: UInt32, id: Int)
        /// A tab is off the link (it hung up, or the link was closed when it came): it hears `closed`.
        case tabClosed(BackendConnection)
        /// The backend is gone, with why and what it last wrote to its error output: every tab hears `closed`.
        case linkClosed(String)
    }

    private let process = Process()
    private let input = Pipe()
    private let patience: Patience

    private let writes = DispatchQueue(label: "swiftty.backend.write")
    private var inputClosed = false

    /// Where the backend's end is seen to: its error output is collected, and its exit awaited and, if need be, forced.
    private let ending = DispatchQueue(label: "swiftty.backend.end")
    /// The end of what the backend wrote to its error output.
    private var errors = Data()
    /// Tells when there is error output to take; nil once that is over.
    private var errorSource: DispatchSourceRead?
    private var hasExited = false
    /// The next step against a backend that doesn't go by itself.
    private var forcing: DispatchWorkItem?
    /// Left when the process has exited and what it wrote to its error output is collected.
    private let finished = DispatchGroup()

    private let lock = NSCondition()
    private var queued: [Item] = []
    private var queuedBytes = 0
    private var drainScheduled = false

    @MainActor private var tabs: [UInt32: BackendConnection] = [:]
    @MainActor private var nextTab: UInt32 = 1
    /// True once the backend is gone, or was told to go.
    @MainActor private(set) var isClosed = false
    @MainActor private var sharedKey: String?

    /// A frame's kind, tab and length.
    private static let headerLength = 9
    /// The longest frame taken. The backend's longest are a file's text and a program's
    /// captured output (4 MB each before they are written as JSON).
    static let longestFrame = 64 << 20
    /// How much is read from the backend's output at a time.
    private static let readChunk = 64 << 10
    /// The most typing (or pasting) sent to the backend as one frame.
    static let typedStretch = 1 << 20
    /// How much of what comes before the backend's first words is kept while looking for them.
    private static let preambleKept = 1 << 20
    /// Output held for the main queue before reading pauses.
    private static let highWater = 4 << 20
    /// How much is read from the backend's error output at a time.
    private static let errorChunk = 4 << 10
    /// How much of the end of the error output is kept.
    private static let errorsKept = 2000
    @MainActor private static var shared: [String: BackendLink] = [:]

    /// - Parameters:
    ///   - environment: the backend's own environment; nil for the app's.
    ///   - patience: how long it is given to end by itself.
    init(executable: String, arguments: [String] = [], environment: [String: String]? = nil, patience: Patience = Patience()) throws {
        self.patience = patience
        if let environment { process.environment = environment }
        let output = Pipe(), errorOutput = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errorOutput
        process.currentDirectoryURL = URL(fileURLWithPath: NSHomeDirectory())
        // Writing to a backend that is gone is an error to handle (see `write`), not a signal that ends the app.
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        // Its error output is taken as it comes and never waited for (see `collectErrors`).
        let errorHandle = errorOutput.fileHandleForReading
        let flags = fcntl(errorHandle.fileDescriptor, F_GETFL)
        guard flags != -1, fcntl(errorHandle.fileDescriptor, F_SETFL, flags | O_NONBLOCK) != -1 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: errorHandle.fileDescriptor, queue: ending)
        source.setEventHandler { [weak self] in self?.errorsCame() }
        source.setCancelHandler {
            do {
                try errorHandle.close()
            } catch {
                Backend.log.error("The backend's error output couldn't be closed: \(String(describing: error), privacy: .public)")
            }
        }
        errorSource = source
        source.activate()
        finished.enter()
        process.terminationHandler = { [weak self, finished] _ in
            guard let self else { finished.leave(); return }
            ending.async {
                self.exited()
                finished.leave()
            }
        }
        do {
            try process.run()
        } catch {
            finished.leave()
            source.cancel()
            throw error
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

    /// The number a new tab will have on the link.
    @MainActor
    fileprivate func reserve() -> UInt32 {
        defer { nextTab += 1 }
        return nextTab
    }

    /// A tab joins under the number it reserved. On a link that is closed already, it
    /// hears `closed` instead.
    @MainActor
    fileprivate func attach(_ tab: BackendConnection, as number: UInt32) {
        if isClosed {
            enqueue([.tabClosed(tab)])
        } else {
            tabs[number] = tab
        }
    }

    /// A tab is done with the link. Nothing the backend says reaches it any more; its
    /// `closed` is handed over behind what waits for the main queue now, so never while
    /// whoever hung up is still at it. The backend goes with its last tab.
    @MainActor
    fileprivate func detach(_ number: UInt32) {
        guard let tab = tabs.removeValue(forKey: number) else { return }
        enqueue([.tabClosed(tab)])
        guard tabs.isEmpty else { return }
        forget()
        shutDown()
    }

    // MARK: Reading

    /// The reader thread: frames from the backend's output, until it ends.
    private func read(_ handle: FileHandle) {
        let fd = handle.fileDescriptor
        let decoder = JSONDecoder()
        var buffer = Data()
        var started = false
        var chunk = [UInt8](repeating: 0, count: Self.readChunk)
        /// What in the stream can't be followed, once something can't.
        var problem: String?
        func number(at offset: Int) -> Int {
            buffer[(buffer.startIndex + offset)..<(buffer.startIndex + offset + 4)].reduce(0) { $0 << 8 | Int($1) }
        }
        while problem == nil {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n < 0 && errno == EINTR { continue }
            if n < 0 { problem = "The backend's output couldn't be read: \(String(cString: strerror(errno)))." }
            guard n > 0 else { break }
            buffer.append(contentsOf: chunk[..<n])
            if !started {
                // Whatever a server's login files print comes before the backend's first words.
                guard let magic = buffer.range(of: Backend.magic) else {
                    if buffer.count > Self.preambleKept { buffer.removeFirst(buffer.count - Backend.magic.count) }
                    continue
                }
                buffer.removeSubrange(buffer.startIndex..<magic.upperBound)
                started = true
            }
            var items: [Item] = []
            var bytes = 0
            frames: while buffer.count >= Self.headerLength {
                let start = buffer.startIndex
                let tab = UInt32(number(at: 1)), length = number(at: 5)
                // A header that makes no sense is noticed as it comes, not once the payload it claims has.
                guard let kind = Kind(rawValue: Character(Unicode.Scalar(buffer[start]))) else {
                    problem = "The backend sent a frame of a kind Swiftty doesn't know (0x\(String(buffer[start], radix: 16)))."
                    break frames
                }
                guard length <= Self.longestFrame else {
                    problem = "The backend sent a frame of \(length) bytes, more than Swiftty takes."
                    break frames
                }
                guard kind != .bytes || length >= 4 else {
                    problem = "The backend sent a stretch of a file without the request it answers (\(length) bytes, where the id alone takes 4)."
                    break frames
                }
                guard buffer.count >= Self.headerLength + length else { break frames }
                let payload = Data(buffer[(start + Self.headerLength)..<(start + Self.headerLength + length)])
                switch kind {
                case .output:
                    items.append(.event(tab: tab, .output(payload)))
                    bytes += length
                case .json:
                    if let item = Self.item(json: payload, tab: tab, decoder: decoder) { items.append(item) }
                case .bytes:
                    var message = BackendMessage()
                    message.re = payload.prefix(4).reduce(0) { $0 << 8 | Int($1) }
                    message.result = "bytes"
                    message.bytes = payload.dropFirst(4)
                    items.append(.event(tab: tab, .message(message)))
                }
                buffer.removeSubrange(start..<(start + Self.headerLength + length))
            }
            if !items.isEmpty {
                enqueue(items, bytes: bytes)
                waitForRoom()
            }
        }
        if let problem {
            Backend.log.error("The backend's stream can't be followed. \(problem, privacy: .public)")
            // Nothing more is read: a backend in the middle of writing learns so at once, rather than wait for room.
            do {
                try handle.close()
            } catch {
                Backend.log.error("The backend's output couldn't be closed: \(String(describing: error), privacy: .public)")
            }
        }
        // Nothing more will be heard, so the backend is told to go if it isn't going already.
        // The tabs hear of it when it has exited: what it said last is collected by then.
        shutDown()
        finished.wait()
        let said = ending.sync { String(decoding: errors, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
        enqueue([.linkClosed([problem ?? "", said].filter { !$0.isEmpty }.joined(separator: "\n"))])
    }

    /// What a JSON frame says. One that can't be read is logged, and when it answers a
    /// request, whoever asked still gets an answer (nil) rather than waiting for good.
    private static func item(json payload: Data, tab: UInt32, decoder: JSONDecoder) -> Item? {
        do {
            return .event(tab: tab, .message(try decoder.decode(BackendMessage.self, from: payload)))
        } catch {
            Backend.log.error("A message from the backend couldn't be read: \(String(describing: error), privacy: .public)")
            struct Reply: Decodable { var re: Int? }
            // Only the id is looked for: why the message as a whole can't be read is logged above.
            guard let id = (try? decoder.decode(Reply.self, from: payload))?.re else { return nil }
            return .unreadableReply(tab: tab, id: id)
        }
    }

    /// Add to what waits for the main queue, behind what waits already.
    private func enqueue(_ items: [Item], bytes: Int = 0) {
        lock.lock()
        queued += items
        queuedBytes += bytes
        if !drainScheduled {
            drainScheduled = true
            DispatchQueue.main.async { MainActor.assumeIsolated { self.drain() } }
        }
        lock.unlock()
    }

    /// On the reader thread: when the app is behind on drawing, stop reading until it has
    /// caught up, so a program that prints without end can't fill memory.
    private func waitForRoom() {
        lock.lock()
        while queuedBytes > Self.highWater { lock.wait() }
        lock.unlock()
    }

    @MainActor
    private func drain() {
        lock.lock()
        let items = queued
        queued = []
        queuedBytes = 0
        drainScheduled = false
        lock.broadcast()
        lock.unlock()
        for item in items {
            switch item {
            case .event(let number, let event):
                tabs[number]?.heard(event)
            case .unreadableReply(let number, let id):
                tabs[number]?.unanswered(id)
            case .tabClosed(let tab):
                tab.ended("")
            case .linkClosed(let said):
                forget()
                let open = tabs.sorted { $0.key < $1.key }.map(\.value)
                tabs = [:]
                open.forEach { $0.ended(said) }
            }
        }
    }

    // MARK: Writing

    fileprivate func write(kind: Unicode.Scalar, tab: UInt32, _ payload: Data) {
        var header = Data([UInt8(ascii: kind)])
        withUnsafeBytes(of: tab.bigEndian) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(payload.count).bigEndian) { header.append(contentsOf: $0) }
        let frame = header + payload
        writes.async { [self] in
            guard !inputClosed else { return }
            do {
                try input.fileHandleForWriting.write(contentsOf: frame)
            } catch {
                // The backend reads no more: nothing more can be asked of it.
                Backend.log.error("Writing to the backend failed: \(String(describing: error), privacy: .public)")
                shutDown()
            }
        }
    }

    // MARK: Ending

    /// Nothing more is wanted of the backend. Its input closes, at which it ends what
    /// runs in its tabs and exits; one that hasn't after a while is told to, then made to.
    private func shutDown() {
        writes.async { [self] in closeInput() }
        ending.async { [self] in expectExit() }
    }

    /// On `writes`.
    private func closeInput() {
        guard !inputClosed else { return }
        inputClosed = true
        do {
            try input.fileHandleForWriting.close()
        } catch {
            Backend.log.error("The backend's input couldn't be closed: \(String(describing: error), privacy: .public)")
        }
    }

    /// On `ending`: the backend is to exit now, and is held to it.
    private func expectExit() {
        guard !hasExited, forcing == nil else { return }
        let terminating = DispatchWorkItem { [self] in
            if process.isRunning { process.terminate() }
            let killing = DispatchWorkItem { [self] in
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
            forcing = killing
            ending.asyncAfter(deadline: .now() + patience.beforeKilling, execute: killing)
        }
        forcing = terminating
        ending.asyncAfter(deadline: .now() + patience.beforeTerminating, execute: terminating)
    }

    /// On `ending`: the process has exited. Nothing is left to force, and what it wrote
    /// to its error output is all in the pipe: it is taken, and the pipe's own end not
    /// waited for (something the backend started may hold it open for long).
    private func exited() {
        hasExited = true
        forcing?.cancel()
        forcing = nil
        guard let source = errorSource else { return }
        collectErrors(from: source)
        source.cancel()
        errorSource = nil
    }

    /// On `ending`: there is error output to take, or it ended.
    private func errorsCame() {
        guard let source = errorSource, collectErrors(from: source) else { return }
        source.cancel()
        errorSource = nil
    }

    /// On `ending`: take what the error output holds now, keeping the end of it.
    /// - Returns: true when the error output is over.
    @discardableResult
    private func collectErrors(from source: DispatchSourceRead) -> Bool {
        let fd = Int32(source.handle)
        var chunk = [UInt8](repeating: 0, count: Self.errorChunk)
        while true {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n > 0 {
                errors.append(contentsOf: chunk[..<n])
                if errors.count > Self.errorsKept { errors.removeFirst(errors.count - Self.errorsKept) }
            } else if n == 0 {
                return true
            } else if errno == EAGAIN {
                return false
            } else if errno != EINTR {
                Backend.log.error("The backend's error output couldn't be read: \(String(cString: strerror(errno)), privacy: .public)")
                return true
            }
        }
    }
}

/// One tab's conversation with a backend: its folder, variables and running program live
/// there, apart from those of the other tabs on the same link.
final class BackendConnection: Sendable {
    enum Event: Sendable {
        case message(BackendMessage)
        /// What the running program printed.
        case output(Data)
        /// The tab is off its backend. When the backend went by itself, with why: what in its
        /// stream couldn't be followed, and what it last wrote to its error output.
        case closed(String)
    }

    private let link: BackendLink
    private let tab: UInt32
    private let onEvent: @MainActor (Event) -> Void
    @MainActor private var handlers: [Int: @MainActor (BackendMessage?) -> Void] = [:]
    @MainActor private var nextID = 1
    @MainActor private(set) var isClosed = false

    /// A new tab on a backend that may serve others.
    @MainActor
    init(on link: BackendLink, onEvent: @escaping @MainActor (Event) -> Void) {
        self.link = link
        self.onEvent = onEvent
        tab = link.reserve()
        link.attach(self, as: tab)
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

    /// The answer to a request came, and couldn't be read.
    @MainActor
    fileprivate func unanswered(_ id: Int) {
        handlers.removeValue(forKey: id)?(nil)
    }

    /// The tab is off the link: whoever still waits for an answer hears nil, then `closed` is said.
    @MainActor
    fileprivate func ended(_ said: String) {
        guard !isClosed else { return }
        isClosed = true
        let waiting = handlers
        handlers = [:]
        for (_, handler) in waiting.sorted(by: { $0.key < $1.key }) { handler(nil) }
        onEvent(.closed(said))
    }

    /// A request as the JSON a frame carries; nil, and logged, when it can't be written as that.
    private func encoded(_ request: BackendRequest) -> Data? {
        do {
            return try JSONEncoder().encode(request)
        } catch {
            Backend.log.error("A request to the backend (\(request.op, privacy: .public)) couldn't be written as JSON: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    /// Say something that needs no answer.
    func send(_ request: BackendRequest) {
        if let data = encoded(request) { link.write(kind: "J", tab: tab, data) }
    }

    /// Ask something. The answer comes on the main queue, in order with everything else
    /// the backend says; nil when the backend went away first, the tab hung up, or the
    /// request or its answer couldn't be put into words.
    @MainActor
    func request(_ request: BackendRequest, reply: @escaping @MainActor (BackendMessage?) -> Void) {
        var request = request
        request.id = nextID
        guard !isClosed, let data = encoded(request) else { reply(nil); return }
        handlers[nextID] = reply
        nextID += 1
        link.write(kind: "J", tab: tab, data)
    }

    /// Ask something and wait for the answer (see `request`).
    @MainActor
    func ask(_ request: BackendRequest) async -> BackendMessage? {
        await withCheckedContinuation { answered in
            self.request(request) { answered.resume(returning: $0) }
        }
    }

    /// Take the program running in this tab to another tab on the same backend, which
    /// must run nothing: this tab is free then, and the program is what the other one runs.
    ///
    /// `moved` hears true once the backend has moved it: everything the program prints
    /// from there on, and its end, reach the other tab's `onEvent` (what it printed before
    /// reached this tab, in order). It hears false when nothing was moved: the program
    /// had just ended, or the other tab had started something.
    @MainActor
    func moveProgram(to other: BackendConnection, moved: @escaping @MainActor (Bool) -> Void) {
        guard other.link === link else { moved(false); return }
        request(BackendRequest(op: "move", tab: other.tab)) { moved($0?.result == "moved") }
    }

    /// Give the program running in this tab a tab of its own on the same backend, so that
    /// this one can run the next command while the program goes on. The new tab is
    /// returned at once (see `moveProgram` for what it hears, and when); it is closed
    /// again when there was nothing to move.
    @MainActor
    func detachProgram(onEvent: @escaping @MainActor (Event) -> Void, moved: @escaping @MainActor (Bool) -> Void) -> BackendConnection {
        let own = BackendConnection(on: link, onEvent: onEvent)
        moveProgram(to: own) { done in
            if !done { own.close() }
            moved(done)
        }
        return own
    }

    /// A tab on the same backend that is a TCP connection to a port, made from the
    /// backend's machine. It is returned at once; `connected` hears nil once the connection
    /// is made, or why it couldn't be. From then on `type` sends bytes to the port, what
    /// the port sends comes as `output`, and "eof" (in both directions), "took" and
    /// "closed" say how the connection goes (see backend/forward.go). `close` ends it.
    @MainActor
    func dial(host: String, port: Int, onEvent: @escaping @MainActor (Event) -> Void,
              connected: @escaping @MainActor (String?) -> Void) -> BackendConnection {
        let stream = BackendConnection(on: link, onEvent: onEvent)
        stream.request(BackendRequest(op: "dial", host: host, port: port)) { reply in
            connected(reply?.result == "connected" ? nil : (reply?.note?.text ?? "The connection to the machine is gone"))
        }
        return stream
    }

    /// Send what the user typed to the running program.
    func type(_ data: Data) {
        // In stretches the backend takes: a frame has a longest length there too, and a
        // very large paste must not be the one that passes it.
        var rest = data[...]
        while !rest.isEmpty {
            let stretch = rest.prefix(BackendLink.typedStretch)
            link.write(kind: "I", tab: tab, Data(stretch))
            rest = rest.dropFirst(stretch.count)
        }
    }

    /// Hang up: the backend ends what runs in the tab. The other tabs on the link go on.
    /// `closed` follows in its turn (see `BackendLink.detach`), after whoever hung up has
    /// finished what it was doing.
    @MainActor
    func close() {
        guard !isClosed else { return }
        send(BackendRequest(op: "close"))
        link.detach(tab)
    }
}
