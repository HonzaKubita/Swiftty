import Foundation

/// A running swiftty-backend and the conversation with it: on this Mac it is a child
/// process, on a server it is `ssh host swiftty-backend`. Either way the app writes
/// frames to its standard input and reads frames from its standard output.
///
/// Everything the backend says is handed over on the main queue, in the order it was
/// said: a reply always arrives before the output that followed it.
final class BackendConnection: @unchecked Sendable {
    enum Event: Sendable {
        case message(BackendMessage)
        /// What the running program printed.
        case output(Data)
        /// The backend is gone, with what it last wrote to its error output.
        case closed(String)
    }

    private let process = Process()
    private let input = Pipe()
    private let writes = DispatchQueue(label: "swiftty.backend.write")
    private let lock = NSCondition()
    private var queued: [Event] = []
    private var queuedBytes = 0
    private var drainScheduled = false
    private var errors = Data()
    private let onEvent: @MainActor (Event) -> Void
    @MainActor private var handlers: [Int: @MainActor (BackendMessage?) -> Void] = [:]
    @MainActor private var nextID = 1
    @MainActor private(set) var isClosed = false

    /// Output held for the main queue before reading pauses.
    private static let highWater = 4 << 20
    private static let ignoreBrokenPipes: Void = { signal(SIGPIPE, SIG_IGN) }()

    init(executable: String, arguments: [String] = [], onEvent: @escaping @MainActor (Event) -> Void) throws {
        _ = Self.ignoreBrokenPipes
        self.onEvent = onEvent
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

    // MARK: Reading

    private func read(_ handle: FileHandle) {
        let fd = handle.fileDescriptor
        var buffer = Data()
        var started = false
        var chunk = [UInt8](repeating: 0, count: 64 << 10)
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
            var events: [Event] = []
            var bytes = 0
            while buffer.count >= 5 {
                let start = buffer.startIndex
                let length = buffer[(start + 1)..<(start + 5)].reduce(0) { $0 << 8 | Int($1) }
                guard buffer.count >= 5 + length else { break }
                let payload = Data(buffer[(start + 5)..<(start + 5 + length)])
                switch buffer[start] {
                case UInt8(ascii: "O"):
                    events.append(.output(payload))
                    bytes += length
                case UInt8(ascii: "J"):
                    if let message = try? JSONDecoder().decode(BackendMessage.self, from: payload) { events.append(.message(message)) }
                default:
                    break
                }
                buffer.removeSubrange(start..<(start + 5 + length))
            }
            if !events.isEmpty { enqueue(events, bytes: bytes) }
        }
        usleep(50_000)   // let the last of its error output arrive
        lock.lock()
        let message = String(decoding: errors, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        lock.unlock()
        enqueue([.closed(message)], bytes: 0)
    }

    private func enqueue(_ events: [Event], bytes: Int) {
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
        for event in events {
            switch event {
            case .message(let message):
                if let id = message.re {
                    handlers.removeValue(forKey: id)?(message)
                } else {
                    onEvent(event)
                }
            case .output:
                onEvent(event)
            case .closed:
                isClosed = true
                let waiting = handlers
                handlers = [:]
                for (_, handler) in waiting.sorted(by: { $0.key < $1.key }) { handler(nil) }
                onEvent(event)
            }
        }
    }

    // MARK: Writing

    private func write(kind: Character, _ payload: Data) {
        var frame = Data([kind.asciiValue!])
        withUnsafeBytes(of: UInt32(payload.count).bigEndian) { frame.append(contentsOf: $0) }
        frame.append(payload)
        writes.async { [input] in try? input.fileHandleForWriting.write(contentsOf: frame) }
    }

    /// Say something that needs no answer.
    func send(_ request: BackendRequest) {
        if let data = try? JSONEncoder().encode(request) { write(kind: "J", data) }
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
        if !data.isEmpty { write(kind: "I", data) }
    }

    /// Hang up: the backend ends what runs and exits.
    func close() {
        writes.async { [input, process] in
            try? input.fileHandleForWriting.close()
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) { if process.isRunning { process.terminate() } }
        }
    }
}
