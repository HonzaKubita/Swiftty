import CPty
import Foundation

/// A program running on its own pseudo-terminal: the shell behind a tab.
///
/// Output and the exit code are delivered on the main queue. Reads pause while the
/// app is behind on drawing, so a program that prints without end can't fill memory.
final class ShellProcess: @unchecked Sendable {
    /// What to start, and where.
    struct Launch: Sendable {
        var executable: String
        var arguments: [String]
        var environment: [String: String]
        var cwd: String?
    }

    struct SpawnError: Error, CustomStringConvertible {
        var executable: String
        var code: Int32
        var description: String { "Couldn't start \(executable): \(String(cString: strerror(code)))" }
    }

    let pid: pid_t
    private let master: Int32
    private let io = DispatchQueue(label: "swiftty.pty.read")
    private let writes = DispatchQueue(label: "swiftty.pty.write")
    private let lock = NSLock()
    private var reader: DispatchSourceRead?
    private var exitSource: DispatchSourceProcess?
    private var pending = Data()
    private var drainScheduled = false
    private var readerSuspended = false
    private var closed = false
    private var onOutput: (@MainActor (Data) -> Void)?
    private var onExit: (@MainActor (Int32) -> Void)?

    /// Output held for the main queue before reading pauses.
    private static let highWater = 4 << 20

    /// Not tied to the main actor: the handlers set up here run on the process's own queues.
    init(_ launch: Launch, columns: Int, rows: Int, cellWidth: Int, cellHeight: Int,
         onOutput: @escaping @MainActor (Data) -> Void, onExit: @escaping @MainActor (Int32) -> Void) throws {
        var fd: Int32 = -1
        let argv = ([launch.executable] + launch.arguments).map { strdup($0) } + [nil]
        let envp = launch.environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        let px = { (cells: Int, size: Int) in UInt16(clamping: cells * size) }
        let child = swiftty_spawn_on_pty(launch.executable, argv, envp, launch.cwd,
                                         UInt16(clamping: columns), UInt16(clamping: rows),
                                         px(columns, cellWidth), px(rows, cellHeight), &fd)
        guard child > 0 else { throw SpawnError(executable: launch.executable, code: errno) }
        pid = child
        master = fd
        self.onOutput = onOutput
        self.onExit = onExit
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)

        let reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: io)
        reader.setEventHandler { [self] in
            // At the end of output the terminal stays "readable" forever: stop listening.
            if !read() { stopReading() }
        }
        reader.setCancelHandler { [self] in
            lock.withLock { closed = true }
            // After any write already under way, so no write can land on a reused descriptor.
            writes.async { [self] in close(master) }
        }
        self.reader = reader
        reader.resume()

        let exitSource = DispatchSource.makeProcessSource(identifier: child, eventMask: .exit, queue: io)
        exitSource.setEventHandler { [self] in exited() }
        self.exitSource = exitSource
        exitSource.resume()
    }

    // MARK: Reading

    /// On the read queue: take what the program wrote. Returns false at the end of output.
    @discardableResult
    private func read() -> Bool {
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        while true {
            let n = Darwin.read(master, &buffer, buffer.count)
            if n > 0 {
                let paused = lock.withLock { () -> Bool in
                    pending.append(contentsOf: buffer[..<n])
                    if !drainScheduled {
                        drainScheduled = true
                        DispatchQueue.main.async { MainActor.assumeIsolated { self.drain() } }
                    }
                    // The app is behind: stop reading until it has caught up. Suspending
                    // and resuming both happen under the lock, so they always pair up.
                    guard pending.count > Self.highWater, !readerSuspended, let reader else { return false }
                    readerSuspended = true
                    reader.suspend()
                    return true
                }
                if paused { return true }
            } else if n < 0 && (errno == EAGAIN || errno == EINTR) {
                return true
            } else {
                return false   // every writer closed the terminal
            }
        }
    }

    @MainActor
    private func drain() {
        let data = lock.withLock { () -> Data in
            let data = pending
            pending = Data()
            drainScheduled = false
            return data
        }
        if !data.isEmpty { onOutput?(data) }
        lock.withLock { resumeReaderLocked() }
    }

    /// With the lock held: let a paused reader run again.
    private func resumeReaderLocked() {
        guard readerSuspended else { return }
        readerSuspended = false
        reader?.resume()
    }

    /// On the read queue: stop listening to the terminal and close it.
    private func stopReading() {
        lock.withLock {
            guard let reader else { return }
            // A paused source has to run again before it can be cancelled.
            resumeReaderLocked()
            reader.cancel()
            self.reader = nil
        }
    }

    /// On the read queue: the program ended. Deliver what it printed last, then its exit code.
    private func exited() {
        var status: Int32 = 0
        waitpid(pid, &status, 0)
        let code = swiftty_exit_code(status)
        exitSource?.cancel()
        exitSource = nil
        if lock.withLock({ reader != nil }) { read() }
        stopReading()
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                self.drain()
                let onExit = self.onExit
                self.onOutput = nil
                self.onExit = nil
                onExit?(code)
            }
        }
    }

    // MARK: Writing

    /// Send bytes to the program, in order, without blocking the caller.
    func write(_ data: Data) {
        guard !data.isEmpty else { return }
        writes.async { [self] in
            data.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    if lock.withLock({ closed }) { return }
                    let n = Darwin.write(master, raw.baseAddress! + offset, raw.count - offset)
                    if n > 0 {
                        offset += n
                    } else if errno == EAGAIN || errno == EINTR {
                        // The program isn't reading yet: wait until the terminal takes more.
                        var p = pollfd(fd: master, events: Int16(POLLOUT), revents: 0)
                        if poll(&p, 1, 1000) < 0 && errno != EINTR { return }
                    } else {
                        return
                    }
                }
            }
        }
    }

    func resize(columns: Int, rows: Int, cellWidth: Int, cellHeight: Int) {
        guard !lock.withLock({ closed }) else { return }
        _ = swiftty_set_pty_size(master, UInt16(clamping: columns), UInt16(clamping: rows),
                                 UInt16(clamping: columns * cellWidth), UInt16(clamping: rows * cellHeight))
    }

    /// End the program, as closing its terminal window does: hang up, and insist if it stays.
    func terminate() {
        let pid = pid
        kill(pid, SIGHUP)
        io.asyncAfter(deadline: .now() + 2) { [self] in
            if exitSource != nil { kill(pid, SIGKILL) }
        }
    }
}
