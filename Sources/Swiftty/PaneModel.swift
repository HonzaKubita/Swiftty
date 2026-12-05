import AppKit
import Observation
import TerminalKit

/// The command that is running now.
struct CommandRecord: Identifiable, Hashable {
    let id = UUID()
    var command: String
    var startedAt: Date
    /// The shell the line was handed to ("zsh"), when it didn't run directly.
    var viaShell: String?
}

/// What Swiftty itself has to say about a command (a builtin's result, or why it didn't run).
struct BlockNote: Hashable {
    var symbol: String
    var text: String
    var isError = false

    init(symbol: String, text: String, isError: Bool = false) {
        self.symbol = symbol
        self.text = text
        self.isError = isError
    }

    init(_ note: BackendNote) {
        text = note.text
        isError = note.error
        symbol = switch note.kind {
        case "folder": "folder"
        case "set": "equal.circle"
        case "removed": "minus.circle"
        case "variables": "list.bullet.rectangle"
        default: note.error ? "exclamationmark.triangle" : "info.circle"
        }
    }
}

/// A finished command: its own native view in the block list.
struct CommandBlock: Identifiable, Hashable {
    let id: UUID
    var command: String
    var output: StyledText
    var exitCode: Int32?
    var duration: TimeInterval?
    var viaShell: String?
    var note: BlockNote?
    /// What the block shows of a long output: its last lines. The whole of it stays in `output`.
    var preview: StyledText
    /// How many lines of `output` are above the preview.
    var hiddenLines: Int
    /// True when the program printed more than a terminal keeps: `output` is only its end.
    var lostStart = false

    /// A block shows this many lines of a longer output; the rest opens with Show All.
    static let previewLines = 300

    init(id: UUID, command: String, output: StyledText, exitCode: Int32?, duration: TimeInterval? = nil,
         viaShell: String? = nil, note: BlockNote? = nil) {
        self.id = id
        self.command = command
        self.output = output
        self.exitCode = exitCode
        self.duration = duration
        self.viaShell = viaShell
        self.note = note
        let lines = output.lineCount
        // A little over the limit isn't worth hiding anything for.
        if lines > Self.previewLines + 100 {
            preview = output.lastLines(Self.previewLines)
            hiddenLines = lines - Self.previewLines
        } else {
            preview = output
            hiddenLines = 0
        }
    }

    var failed: Bool { (exitCode ?? 0) != 0 }
}

/// What the backend says about its shell: the folder and the variables.
struct ShellContext: Equatable {
    var cwd = NSHomeDirectory()
    var home = NSHomeDirectory()
    var environment: [String: String] = [:]
    var lastExitCode: Int32 = 0
    /// The real shell lines are handed to when the backend can't run them itself.
    var shellName = "zsh"
}

/// One tab's contents. The pane is the front half: it draws, and takes typing. The shell is
/// a swiftty-backend process, on this Mac or on a server over ssh, which keeps the
/// folder and the variables, reads command lines and runs programs.
///
/// Every command gets a terminal of its own: an engine made when the program starts, shown
/// live while it runs, and read as text into the command's block when it ends. Nothing a
/// program does to its terminal (colors, modes, a full-screen display) outlives it.
@MainActor
@Observable
final class PaneModel {
    /// The backend offered for a server that doesn't have it yet.
    struct Offer: Equatable {
        var host: String
        var system: String
        var bytes: Int
    }

    enum Status: Equatable {
        case starting              // the backend is reading the user's environment
        case live
        case connecting(String)    // on the way to another machine: what is happening
        case offer(Offer)          // waiting for "install the backend there?"
        case failed(String)
    }

    enum ShellState: Equatable {
        case prompt    // waiting for a command: the native prompt is active
        case running   // a program runs: keys go to it
    }

    /// How the pane is drawn.
    enum DisplayMode: Equatable {
        case blocks    // native block list + live block for the running command
        case terminal  // the whole grid, for full-screen programs
    }

    /// Called once when the tab should close (`exit`, or the ssh it was opened for ended).
    @ObservationIgnored var onExit: (() -> Void)?

    private(set) var status: Status = .starting {
        didSet {
            #if DEBUG
            if ProcessInfo.processInfo.environment["SWIFTTY_DEBUG_TRACE"] != nil, status != oldValue {
                FileHandle.standardError.write(Data("STATUS \(status) remote=\(remote) \(Thread.callStackSymbols.dropFirst(1).prefix(4).map { $0.split(separator: " ").dropFirst(3).first.map(String.init) ?? "" })\n".utf8))
            }
            #endif
        }
    }
    private(set) var shellState: ShellState = .prompt
    private(set) var isAlternateScreen = false
    private(set) var title = ""
    private(set) var context = ShellContext()
    /// What the plugins have to say about the tab: the pills above the prompt.
    private(set) var pills: [StatusPill] = []
    private(set) var blocks: [CommandBlock] = []
    private(set) var running: CommandRecord?
    /// Rows the live block shows for the running command.
    private(set) var liveRows = 1
    /// True once the backend runs on the other machine (not just ssh in a local tab).
    private(set) var isRemote = false
    var promptText = ""
    /// ⇧⌘E: the environment list is showing.
    var showingEnvironment = false
    /// The block whose whole output is open in the output viewer.
    var viewing: CommandBlock?
    /// The file open in the built-in editor or viewer (`edit`, `view`).
    private(set) var session: DocumentSession?
    /// The file browser, while it is open (`browse`, or a click on the folder pill).
    private(set) var browser: FileBrowser?

    var cwd: String { context.cwd }
    var usesNativePrompt: Bool { !isAlternateScreen }
    var displayMode: DisplayMode { usesNativePrompt ? .blocks : .terminal }
    var runningCommand: CommandRecord? { running }
    var lastFinished: CommandBlock? { blocks.last }

    /// The shell's state, as plugins see it.
    var shell: ShellSnapshot {
        ShellSnapshot(cwd: context.cwd, home: context.home, isLocal: !isRemote, lastExitCode: blocks.last?.exitCode,
                      environment: context.environment, tab: pluginTab.id)
    }

    /// The files of the machine the shell is on, for completion.
    var files: HostFiles {
        guard let backend else { return .local }
        return HostFiles(id: hostID, isLocal: !isRemote, list: { directory, prefix, limit in
            guard let entries = await backend.ask(BackendRequest(op: "list", dir: directory, prefix: prefix, limit: limit))?.entries
            else { return nil }
            return entries.map { DirectoryEntry(name: $0.n, isDirectory: $0.d, isExecutable: $0.x) }
        }, names: { directories in
            await backend.ask(BackendRequest(op: "names", dirs: directories))?.names
        })
    }

    /// Shows the running command's terminal. One view for the tab; its engine changes per command.
    @ObservationIgnored let terminalView: TerminalView
    /// The running command's terminal; nil while nothing runs.
    @ObservationIgnored private(set) var engine: TerminalEngine?
    /// The backend the tab talks to now.
    @ObservationIgnored private var backend: BackendConnection?
    @ObservationIgnored private let startDirectory: String?
    @ObservationIgnored private var grid: (columns: Int, rows: Int, cellWidth: Int, cellHeight: Int)?
    @ObservationIgnored weak var promptView: NSView?
    @ObservationIgnored private var appearanceObservation: NSKeyValueObservation?
    /// The tab as plugins see it: what they may ask of its machine goes through the backend.
    @ObservationIgnored private let pluginTab = PluginTab()
    @ObservationIgnored private var startupFileObservation: NSObjectProtocol?
    /// True once the plugins were told the tab is open.
    @ObservationIgnored private var pluginsKnow = false
    @ObservationIgnored private var hostID = HostModel.localId

    // Another machine: the tab starts on this Mac's backend, which runs the ssh that connects.
    @ObservationIgnored private let destination: String?
    @ObservationIgnored private let hostName: String
    private enum Remote { case none, waiting, detecting, plainSSH, switching }
    @ObservationIgnored private var remote = Remote.none
    @ObservationIgnored private var detectOutput = Data()
    @ObservationIgnored private var machine: SSH.Machine?
    @ObservationIgnored private var remoteCandidate: BackendConnection?

    /// Horizontal space around output: list padding + card padding.
    static let outputInset: CGFloat = 26

    /// - Parameter destination: what ssh is given to reach the tab's machine; nil for this Mac.
    init(cwd: String? = nil, ssh destination: String? = nil, hostName: String = "") {
        startDirectory = cwd
        self.destination = destination
        self.hostName = hostName.isEmpty ? (destination ?? "") : hostName
        remote = destination == nil ? .none : .waiting
        terminalView = TerminalView()
        terminalView.terminalDelegate = self
        // A program that just started shows its block a moment after it began: hand it the
        // keyboard once its terminal is in the window, so typing goes to it (a REPL, a prompt).
        terminalView.onWindowChange = { [weak self] in
            guard let self, self.terminalView.window != nil, self.shellState == .running else { return }
            DispatchQueue.main.async { self.updateFocus() }
        }
        terminalView.sizesGridToBounds = false
        terminalView.rowWindowProvider = { [weak self] frame in self?.liveWindow(for: frame) }
        configureTerminalView()
        appearanceObservation = NSApp.observe(\.effectiveAppearance) { [weak self] _, _ in
            Task { @MainActor in self?.applyTheme() }
        }
        // The startup file of a machine was saved: tabs there that sit at a prompt take it up.
        startupFileObservation = NotificationCenter.default.addObserver(forName: .startupFileChanged, object: nil, queue: .main) { [weak self] note in
            let machine = note.object as? String
            MainActor.assumeIsolated {
                guard let self, machine == self.hostID, self.status == .live, self.shellState == .prompt else { return }
                self.backend?.send(BackendRequest(op: "reloadrc"))
            }
        }
        pluginTab.onPills = { [weak self] pills in
            if let self, pills != self.pills { self.pills = pills }
        }
        pluginTab.machine = PluginTab.Machine(
            run: { [weak self] arguments, folder, limit in
                guard let reply = await self?.backend?.ask(BackendRequest(op: "capture", argv: arguments, dir: folder, limit: limit)),
                      let code = reply.code else { return nil }
                return PluginTab.Output(code: Int(code), out: reply.out ?? "")
            },
            read: { [weak self] path in
                await self?.backend?.ask(BackendRequest(op: "read", path: path))?.out
            },
            write: { [weak self] path, text in
                await self?.backend?.ask(BackendRequest(op: "write", text: text, path: path))?.result == "written"
            },
            list: { [weak self] folder in
                await self?.backend?.ask(BackendRequest(op: "list", dir: folder, limit: 2000))?.entries?
                    .map { DirectoryEntry(name: $0.n, isDirectory: $0.d, isExecutable: $0.x) }
            },
            insert: { [weak self] text in
                guard let self, self.shellState == .prompt else { return }
                self.promptText += text
            },
            submit: { [weak self] line in
                guard let self, self.status == .live, self.shellState == .prompt else { return false }
                self.submit(line)
                return true
            })
        if let destination, let link = BackendLink.existing(for: destination) {
            // Other tabs already talk to that machine's backend: this one joins them, with
            // nothing to connect, ask or install.
            remote = .none
            isRemote = true
            hostID = "ssh:" + destination
            backend = connect(on: link, cwd: nil, machine: hostID)
        } else {
            startLocalBackend()
        }
    }

    // MARK: The backend

    private func startLocalBackend() {
        guard let binary = Backend.binary(for: Backend.localPlatform) else {
            status = .failed("Swiftty's backend is missing from the app.")
            return
        }
        do {
            backend = connect(on: try BackendLink(executable: binary.path), cwd: destination == nil ? startDirectory : nil,
                              machine: HostModel.localId)
        } catch {
            status = .failed("Swiftty's backend didn't start: \(error.localizedDescription)")
        }
    }

    /// Open a tab on a backend and ask it to get ready. Its words reach `heard` with the connection they came from.
    private func connect(on link: BackendLink, cwd: String?, machine: String) -> BackendConnection {
        let box = ConnectionBox()
        let connection = BackendConnection(on: link) { [weak self] event in
            if let self, let connection = box.connection { self.heard(event, from: connection) }
        }
        box.connection = connection
        connection.send(BackendRequest(op: "init", cwd: cwd, lang: Backend.language))
        return connection
    }

    private final class ConnectionBox: @unchecked Sendable { weak var connection: BackendConnection? }

    private func heard(_ event: BackendConnection.Event, from connection: BackendConnection) {
        if connection === remoteCandidate {
            heardFromCandidate(event)
            return
        }
        guard connection === backend else { return }
        switch event {
        case .output(let data):
            receive(data)
        case .message(let message):
            switch message.ev {
            case "state": apply(state: message)
            // Something the backend has to say unasked (a line of the startup file it couldn't use).
            case "note": if let said = message.note { blocks.append(CommandBlock(id: UUID(), command: said.kind == "error" ? "~/.swifttyrc" : "", output: StyledText(), exitCode: said.error ? 1 : 0, note: BlockNote(said))) }
            case "ready": ready()
            case "exit": finished(code: message.code ?? -1)
            default: break
            }
        case .closed(let said):
            backend = nil
            running = nil
            shellState = .prompt
            let what = isRemote ? "The connection to \(hostName) ended." : "Swiftty's backend stopped."
            status = .failed(said.isEmpty ? what : what + "\n" + said)
        }
    }

    private func apply(state message: BackendMessage) {
        var next = context
        if let cwd = message.cwd { next.cwd = cwd }
        if let home = message.home { next.home = home }
        if let env = message.env { next.environment = env }
        if let shell = message.shell { next.shellName = shell }
        if let last = message.lastExit { next.lastExitCode = last }
        guard next != context else { return }
        let before = context
        context = next
        guard pluginsKnow else { return }
        pluginTab.snapshot = shell
        if next.cwd != before.cwd { PluginRegistry.shared.emit(.directoryChanged(from: before.cwd), in: pluginTab) }
        if next.environment != before.environment { PluginRegistry.shared.emit(.environmentChanged, in: pluginTab) }
    }

    /// The backend knows the user's environment: the tab can run commands.
    private func ready() {
        if remote == .waiting {
            status = .connecting("Connecting to \(hostName)…")
        } else {
            status = .live
            atPrompt()
        }
        kick()
    }

    /// Do what was waiting for the backend and the pane's size: connect, or the debug script.
    private func kick() {
        guard grid != nil, shellState == .prompt, backend != nil else { return }
        if remote == .waiting, case .connecting = status, let destination {
            remote = .detecting
            detectOutput = Data()
            execute(SSH.detectCommand(destination), shown: "ssh " + destination)
            return
        }
        #if DEBUG
        if status == .live { DebugAutorun.next(for: self) }
        #endif
    }

    /// The tab is closing: end what runs in it.
    func stop() {
        onExit = nil
        if let session { discardCopy(of: session.document) }
        session = nil
        browser = nil
        if pluginsKnow {
            pluginsKnow = false
            PluginRegistry.shared.closed(pluginTab)
        }
        if let startupFileObservation { NotificationCenter.default.removeObserver(startupFileObservation) }
        backend?.close()
        remoteCandidate?.close()
        backend = nil
        remoteCandidate = nil
    }

    private func receive(_ data: Data) {
        guard let engine else { return }
        if remote == .detecting, detectOutput.count < 1 << 16 { detectOutput.append(data) }
        engine.write(data)
        noteScreen()
        terminalView.refresh()
    }

    private func noteScreen() {
        guard let engine else { return }
        let alt = engine.isAlternateScreen
        if alt != isAlternateScreen {
            isAlternateScreen = alt
            configureTerminalView()
            updateFocus()
        }
    }

    // MARK: Another machine

    /// The connecting ssh ended: it said what the machine is.
    private func connected(code: Int32) {
        guard let destination else { return }
        guard code == 0 else {
            // What ssh said stays in its block; the tab is this Mac's until it is closed.
            remote = .none
            status = .live
            return
        }
        machine = SSH.machine(in: detectOutput)
        guard let machine, let platform = machine.platform, let binary = Backend.binary(for: platform) else {
            // A machine Swiftty has no backend for: its own shell, in the tab.
            plainSSH()
            return
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: binary.path)[.size] as? Int) ?? 0
        if machine.has(binary) {
            startRemoteBackend()
        } else if !machine.installed.isEmpty {
            // It has the backend of another build: replace it (the user said yes once).
            install(binary, on: destination)
        } else {
            status = .offer(Offer(host: hostName, system: machine.description, bytes: size))
            updateFocus()
            #if DEBUG
            // SWIFTTY_DEBUG_OFFER=accept|decline: answer the question after a moment.
            if let answer = ProcessInfo.processInfo.environment["SWIFTTY_DEBUG_OFFER"] {
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(3))
                    if answer == "accept" { self?.acceptOffer() } else { self?.declineOffer() }
                }
            }
            #endif
        }
    }

    /// Yes to "install the backend there?".
    func acceptOffer() {
        guard case .offer = status, let destination, let platform = machine?.platform,
              let binary = Backend.binary(for: platform) else { return }
        install(binary, on: destination)
    }

    /// No: the machine's own shell, in the tab.
    func declineOffer() {
        guard case .offer = status else { return }
        plainSSH()
    }

    private func install(_ binary: URL, on destination: String) {
        status = .connecting("Installing Swiftty's backend on \(hostName)…")
        Task { [weak self] in
            let problem = await SSH.install(binary, on: destination)
            guard let self, self.backend != nil else { return }
            if let problem {
                self.note("ssh " + destination, BlockNote(symbol: "exclamationmark.triangle",
                                                          text: "Couldn't install the backend: \(problem)", isError: true))
                self.plainSSH()
            } else {
                self.startRemoteBackend()
            }
        }
    }

    private func startRemoteBackend() {
        guard let destination else { return }
        remote = .switching
        status = .connecting("Starting Swiftty's backend on \(hostName)…")
        do {
            // One connection per machine: every tab there shares it.
            remoteCandidate = connect(on: try BackendLink.shared(for: destination), cwd: nil, machine: "ssh:" + destination)
        } catch {
            plainSSH()
        }
    }

    private func heardFromCandidate(_ event: BackendConnection.Event) {
        guard let candidate = remoteCandidate, let destination else { return }
        switch event {
        case .message(let message) where message.ev == "state":
            // The other machine's folder and variables replace this Mac's.
            context = ShellContext()
            backend?.close()
            backend = candidate
            remoteCandidate = nil
            isRemote = true
            hostID = "ssh:" + destination
            apply(state: message)
        case .closed(let said):
            remoteCandidate = nil
            note("ssh " + destination, BlockNote(symbol: "exclamationmark.triangle",
                                                 text: "The backend on \(hostName) didn't start" + (said.isEmpty ? "." : ": " + said), isError: true))
            plainSSH()
        default:
            break
        }
    }

    /// Fall back to the machine's own shell: plain ssh, running in this Mac's tab.
    private func plainSSH() {
        guard let destination else { return }
        remote = .plainSSH
        status = .live
        execute([SSH.executable] + SSH.options(interactive: true) + ["--", destination], shown: "ssh " + destination)
    }

    // MARK: Running commands

    private var size: BackendRequest {
        BackendRequest(op: "", cols: grid?.columns, rows: grid?.rows,
                       xpx: (grid?.columns ?? 0) * (grid?.cellWidth ?? 0), ypx: (grid?.rows ?? 0) * (grid?.cellHeight ?? 0))
    }

    /// How a line would run. The answer may come after the text has changed again.
    func plan(_ text: String, cycle: Bool = false, reply: @escaping @MainActor (ShellPlan) -> Void) {
        guard status == .live, let backend, !text.trimmingCharacters(in: .whitespaces).isEmpty else {
            reply(ShellPlan())
            return
        }
        backend.request(BackendRequest(op: cycle ? "cycle" : "plan", text: text)) { reply($0?.plan ?? ShellPlan()) }
    }

    /// Run the prompt's text. `done` hears false when it stays in the prompt (the line
    /// can't run as it is; the prompt says why).
    /// - Parameter inShell: hand the whole line to the real shell, whatever it is (⌘Return).
    func submit(_ text: String, inShell: Bool = false, fromPrompt: Bool = true, done: (@MainActor (Bool) -> Void)? = nil) {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // While a file is open over the pane nothing runs: opening another would drop what was typed into it.
        guard status == .live, shellState == .prompt, grid != nil, session == nil, browser == nil, let backend else { done?(false); return }
        guard !line.isEmpty else { done?(true); return }
        var request = size
        request.op = "run"
        request.text = line
        request.shell = inShell
        backend.request(request) { [weak self] message in
            guard let self, let message else { done?(false); return }
            switch message.result {
            case "started":
                if fromPrompt { self.accept(line) }
                self.began(CommandRecord(command: line, startedAt: Date(), viaShell: message.viaShell == true ? self.context.shellName : nil))
            case "note":
                if fromPrompt { self.accept(line) }
                if let said = message.note { self.note(line, BlockNote(said)) }
            case "variables":
                if fromPrompt { self.accept(line) }
                self.showingEnvironment = true
                self.note(line, BlockNote(symbol: "list.bullet.rectangle", text: "\(self.context.environment.count) variables"))
            case "clear":
                if fromPrompt { self.accept(line) }
                self.clearScreen()
                self.commandEnded()
            case "browse":
                // The file browser opens over the pane, on the tab's folder.
                if fromPrompt { self.accept(line) }
                if let path = message.path { self.browse(path) }
            case "edit", "view":
                // Swiftty's own editor and viewer open over the pane.
                if fromPrompt { self.accept(line) }
                guard let path = message.path else { break }
                let shown = self.shell.abbreviated(path)
                let viewing = message.result == "view"
                self.open(viewing
                    ? .viewing(path: path, shownPath: shown, text: message.out, size: message.size ?? 0)
                    : OpenDocument(path: path, shownPath: shown, text: message.out ?? "", isNew: message.out == nil,
                                   size: message.size ?? 0, mode: .edit))
                self.note(line, BlockNote(symbol: viewing ? "eye" : "square.and.pencil", text: shown))
            case "exit":
                if fromPrompt { self.accept(line) }
                let onExit = self.onExit
                self.onExit = nil
                onExit?()
            case "empty":
                break
            default:
                NSSound.beep()
                done?(false)
                return
            }
            done?(true)
        }
    }

    /// Start a program by its arguments, past the command line (the ssh that connects).
    private func execute(_ argv: [String], shown: String) {
        guard let backend else { return }
        var request = size
        request.op = "exec"
        request.argv = argv
        backend.request(request) { [weak self] message in
            guard let self, let message else { return }
            if message.result == "started" {
                self.began(CommandRecord(command: shown, startedAt: Date()))
            } else {
                self.remote = .none
                self.status = .live
                self.note(shown, BlockNote(message.note ?? BackendNote(kind: "error", text: "Couldn't start ssh", error: true)))
            }
        }
    }

    private func accept(_ line: String) {
        CommandHistory.shared.add(line)
        promptText = ""
    }

    /// A block for something that ran no program.
    private func note(_ line: String, _ note: BlockNote) {
        blocks.append(CommandBlock(id: UUID(), command: line, output: StyledText(),
                                   exitCode: note.isError ? 1 : 0, note: note))
        commandEnded()
    }

    /// A fresh terminal for a command, the size of the pane's grid.
    private func makeEngine() -> TerminalEngine? {
        guard let grid, let engine = try? TerminalEngine(columns: grid.columns, rows: grid.rows) else { return nil }
        engine.resize(columns: grid.columns, rows: grid.rows, cellWidth: grid.cellWidth, cellHeight: grid.cellHeight)
        engine.onTitleChanged = { [weak self] t in self?.title = t }
        engine.onBell = { NSSound.beep() }
        // Programs ask the terminal things (cursor position, colors): answer them.
        engine.onReply = { [weak self] data in self?.backend?.type(data) }
        applyTheme(to: engine)
        return engine
    }

    /// The backend started a program: it gets a terminal of its own.
    private func began(_ record: CommandRecord) {
        engine = makeEngine()
        terminalView.engine = engine
        running = record
        liveRows = 1
        shellState = .running
        if pluginsKnow, remote == .none || remote == .switching { PluginRegistry.shared.emit(.commandStarted(command: record.command), in: pluginTab) }
        configureTerminalView()
        updateFocus()
    }

    /// The program ended: what its terminal holds becomes the block's text, and the terminal goes.
    private func finished(code: Int32) {
        guard let record = running else { return }
        // A full-screen program that was killed never left its full screen: what it printed
        // before entering it is the output.
        if engine?.isAlternateScreen == true { engine?.write(Data("\u{1b}[?1049l".utf8)) }
        let output = engine?.captureOutput() ?? StyledText()
        // The terminal drops its oldest lines a page at a time, a little before the limit.
        let lostStart = (engine?.totalRows ?? 0) >= TerminalEngine.defaultScrollbackLines * 9 / 10
        engine = nil
        terminalView.engine = nil
        title = ""
        isAlternateScreen = false

        let phase = remote
        #if DEBUG
        if ProcessInfo.processInfo.environment["SWIFTTY_DEBUG_TRACE"] != nil {
            FileHandle.standardError.write(Data("FINISHED \(record.command) code=\(code) phase=\(phase) lines=\(output.plainText.split(separator: "\n", omittingEmptySubsequences: false).count) output=\(output.plainText.prefix(60))\n".utf8))
        }
        #endif
        // Connecting quietly leaves no block behind; only a failed attempt shows what ssh said.
        if !(phase == .detecting && code == 0) {
            var block = CommandBlock(id: record.id, command: record.command, output: output, exitCode: code,
                                     duration: Date().timeIntervalSince(record.startedAt), viaShell: record.viaShell)
            block.lostStart = lostStart
            blocks.append(block)
        }
        running = nil
        shellState = .prompt
        configureTerminalView()
        terminalView.refresh()
        updateFocus()
        if pluginsKnow, phase == .none || phase == .switching {
            pluginTab.snapshot = shell
            PluginRegistry.shared.emit(.commandFinished(command: record.command, exitCode: Int(code),
                                                        seconds: Date().timeIntervalSince(record.startedAt)), in: pluginTab)
        }
        switch phase {
        case .detecting:
            connected(code: code)
        case .plainSSH:
            remote = .none
            // A tab that was the other machine's shell goes with it, unless it failed.
            if code == 0, let onExit {
                self.onExit = nil
                onExit()
            }
        default:
            commandEnded()
        }
    }

    private func commandEnded() {
        atPrompt()
        #if DEBUG
        if status == .live { DebugAutorun.next(for: self) }
        #endif
    }

    /// The tab waits for a command: tell the plugins, which look at it as it is now (its
    /// folder, variables, last exit) and say what they see.
    private func atPrompt() {
        guard backend != nil, status == .live || remote == .switching else { return }
        pluginTab.snapshot = shell
        pluginTab.hostName = isRemote ? hostName : "This Mac"
        if !pluginsKnow {
            pluginsKnow = true
            PluginRegistry.shared.opened(pluginTab)
        }
        PluginRegistry.shared.emit(.prompt, in: pluginTab)
    }

    /// A click on a pill that runs a command (the folder pill opens the file browser): the
    /// line runs as if typed, without touching what is in the command line or its history.
    func run(pill: StatusPill) {
        guard let line = pill.run, !line.isEmpty else { return }
        submit(line, fromPrompt: false)
    }

    /// Open the file browser on a folder of the tab's machine.
    private func browse(_ folder: String) {
        browser = FileBrowser(folder: folder, tab: FileBrowser.Tab(
            list: { [weak self] folder in
                await self?.backend?.ask(BackendRequest(op: "list", dir: folder, limit: 5000))?.entries?
                    .map { DirectoryEntry(name: $0.n, isDirectory: $0.d, isExecutable: $0.x) }
            },
            goTo: { [weak self] folder in
                guard let note = await self?.backend?.ask(BackendRequest(op: "cd", path: folder))?.note else { return "The tab is gone" }
                return note.error ? note.text : nil
            },
            view: { [weak self] file in
                guard let self, let reply = await self.backend?.ask(BackendRequest(op: "open", path: file)) else { return "The tab is gone" }
                guard reply.result == "view", let path = reply.path else { return reply.note?.text ?? "Can't open that" }
                self.open(.viewing(path: path, shownPath: self.shell.abbreviated(path), text: reply.out, size: reply.size ?? 0))
                return nil
            },
            close: { [weak self] in
                guard let self, let browser = self.browser else { return }
                self.browser = nil
                // What the browsing came to, as one line of the tab's history.
                if browser.folder != browser.start {
                    self.note("browse", BlockNote(symbol: "folder", text: self.shell.abbreviated(browser.folder)))
                }
                DispatchQueue.main.async { self.focus() }
            },
            home: context.home, isRemote: isRemote, machineName: isRemote ? hostName : "This Mac"))
        browser?.focus()
    }

    /// Open a file in the editor or the viewer, over the pane.
    private func open(_ document: OpenDocument) {
        session = DocumentSession(document, tab: DocumentSession.Tab(
            write: { [weak self] text, path in
                guard let self else { return "The tab is gone" }
                return await self.write(text, to: path)
            },
            localFile: { [weak self] document, progress in await self?.localFile(for: document, progress: progress) },
            discardCopy: { [weak self] in self?.discardCopy(of: $0) },
            close: { [weak self] in
                self?.session = nil
                DispatchQueue.main.async { self?.focus() }
            },
            isRemote: isRemote, machineName: machineName))
    }

    /// Save a text file on the tab's machine (the editor's Save). Returns what went wrong, if anything.
    func write(_ text: String, to path: String) async -> String? {
        guard let reply = await backend?.ask(BackendRequest(op: "write", text: text, path: path)) else {
            return "The tab's connection is gone"
        }
        return reply.result == "written" ? nil : (reply.note?.text ?? "Couldn't save the file")
    }

    /// Where the viewer can read a file from: the file itself for a tab on this Mac; for a
    /// tab on a server, a copy brought over piece by piece (nil when that didn't work).
    func localFile(for document: OpenDocument, progress: @escaping @MainActor (Double) -> Void) async -> URL? {
        guard isRemote else { return URL(fileURLWithPath: document.path) }
        guard let backend else { return nil }
        let folder = Self.copies.appendingPathComponent(document.id.uuidString, isDirectory: true)
        let copy = folder.appendingPathComponent(document.name)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: copy.path, contents: nil)
            let file = try FileHandle(forWritingTo: copy)
            defer { try? file.close() }
            // Several pieces are asked for at once, so the connection never waits for the
            // next question; they are written in their order.
            let piece: Int64 = 256 << 10, atOnce: Int64 = 6
            var offset: Int64 = 0
            fetching: while true {
                try Task.checkCancellation()
                let start = offset
                let replies = await withTaskGroup(of: (Int64, BackendMessage?).self) { group -> [BackendMessage?] in
                    for index in 0..<atOnce {
                        group.addTask {
                            (index, await backend.ask(BackendRequest(op: "bytes", limit: Int(piece), path: document.path, offset: start + index * piece)))
                        }
                    }
                    var answers = [BackendMessage?](repeating: nil, count: Int(atOnce))
                    for await (index, reply) in group { answers[Int(index)] = reply }
                    return answers
                }
                for reply in replies {
                    guard let reply, reply.result == "bytes", let bytes = reply.bytes else { throw CancellationError() }
                    if bytes.isEmpty { break fetching }
                    try file.write(contentsOf: bytes)
                    offset += Int64(bytes.count)
                    // A short piece is the file's last.
                    if Int64(bytes.count) < piece { break fetching }
                }
                progress(document.size > 0 ? min(Double(offset) / Double(document.size), 1) : 0)
            }
            progress(1)
            return copy
        } catch {
            try? FileManager.default.removeItem(at: folder)
            return nil
        }
    }

    /// The copy of a server's file that was brought over for the viewer isn't needed any more.
    func discardCopy(of document: OpenDocument) {
        try? FileManager.default.removeItem(at: Self.copies.appendingPathComponent(document.id.uuidString, isDirectory: true))
    }

    /// Where the viewer keeps the files it brought over from servers, while they are open.
    private static let copies: URL = {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("SwifttyViewer", isDirectory: true)
        // Copies left by a Swiftty that didn't get to close its viewer (it was killed).
        try? FileManager.default.removeItem(at: folder)
        return folder
    }()

    /// Ask the tab's backend something from outside the command line (the startup file's sheet).
    func ask(_ request: BackendRequest) async -> BackendMessage? {
        await backend?.ask(request)
    }

    /// The tab's machine, as the app names machines ("local", "ssh:host").
    var machineID: String { hostID }
    /// The tab's machine, as people name it.
    var machineName: String { isRemote ? hostName : "this Mac" }

    /// Set or remove a variable from outside the command line (the environment list).
    func setVariable(_ name: String, to value: String?) {
        backend?.send(BackendRequest(op: "setenv", name: name, value: value))
    }

    // MARK: Terminal view

    /// The live block shows only the running command's rows; full-screen mode shows everything.
    private func configureTerminalView() {
        if displayMode == .blocks {
            terminalView.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
            terminalView.backgroundOverride = .clear
            terminalView.forwardsScrolling = true
        } else {
            terminalView.contentInsets = NSEdgeInsets(top: 10, left: Self.outputInset, bottom: 10, right: Self.outputInset)
            terminalView.backgroundOverride = .textBackgroundColor
            terminalView.forwardsScrolling = false
        }
        terminalView.showsCursor = shellState != .prompt || isAlternateScreen
        terminalView.refresh()
    }

    /// The rows of the running command's terminal that it has written so far: the live
    /// block grows with the output instead of showing a screenful of blank rows.
    private func liveWindow(for frame: TerminalFrame) -> Range<Int>? {
        guard displayMode == .blocks else { return nil }
        let cursorIndex = frame.cursor.y - frame.firstRow
        guard cursorIndex >= 0, cursorIndex < frame.cells.count else { return nil }
        var last = frame.cursor.y
        // Leave out a blank cursor row at the end, unless it's all there is.
        if last > 0, frame.cells[cursorIndex].allSatisfy(\.isBlank) { last -= 1 }
        let count = max(1, last + 1)
        if count != liveRows {
            DispatchQueue.main.async { [weak self] in self?.liveRows = count }
        }
        return 0..<count
    }

    /// Size the terminal grid from the pane's size.
    func layout(size: CGSize, promptHeight: CGFloat) {
        let cell = terminalView.cellSize
        guard cell.width > 0, cell.height > 0, size.width > 0 else { return }
        let cols = Int((size.width - Self.outputInset * 2) / cell.width)
        let reserve = usesNativePrompt ? promptHeight + 20 : 0
        let rows = Int((size.height - reserve - 20) / cell.height)
        terminalView.setGrid(columns: max(cols, 20), rows: max(rows, 5))
    }

    /// Put keyboard focus where typing should go.
    func updateFocus() {
        terminalView.showsCursor = !(shellState == .prompt && !isAlternateScreen)
        guard let window = terminalView.window ?? promptView?.window else { return }
        let responder = window.firstResponder
        let ownsFocus = responder === terminalView || (promptView != nil && responder === promptView)
        guard ownsFocus || responder === window else { return }
        focus()
    }

    func focus() {
        // The editor or the Markdown viewer is open over the pane: the keys are its.
        guard session == nil else { return }
        // The file browser is open: the keys are its list's.
        if let browser { browser.focus(); return }
        if usesNativePrompt && shellState == .prompt && status == .live, let promptView, let window = promptView.window {
            window.makeFirstResponder(promptView)
        } else if let window = terminalView.window {
            window.makeFirstResponder(terminalView)
        }
    }

    // MARK: Commands

    /// Run a finished block's command again, the way it ran before.
    func rerun(_ block: CommandBlock) {
        submit(block.command, inShell: block.viaShell != nil)
    }

    /// How the running program can be ended from outside it.
    enum Stop: String {
        case terminate = "TERM"  // ⌘.: asks it to end (it may clean up first)
        case kill = "KILL"       // ⌥⌘.: ends it at once
    }

    /// Stop or kill the running program, whatever it does with the keys it gets.
    func stop(_ how: Stop) {
        guard shellState == .running else { return }
        backend?.send(BackendRequest(op: "signal", signal: how.rawValue))
    }

    /// ⌘K: remove the finished blocks. (A running program keeps its own terminal.)
    func clearScreen() {
        blocks.removeAll()
    }

    /// The appearance changed: the running command's terminal follows.
    private func applyTheme() {
        if let engine { applyTheme(to: engine) }
        terminalView.refresh()
    }

    private func applyTheme(to engine: TerminalEngine) {
        let dark = NSApp.effectiveAppearance.isDark
        engine.setDefaultColors(
            foreground: RGB(hex: TerminalTheme.foreground(dark: dark)),
            background: RGB(hex: TerminalTheme.background(dark: dark)),
            cursor: RGB(hex: TerminalTheme.foreground(dark: dark)),
            palette: Dictionary(uniqueKeysWithValues: (dark ? TerminalTheme.darkPalette : TerminalTheme.lightPalette)
                .enumerated().compactMap { i, hex in RGB(hex: hex).map { (i, $0) } }))
        terminalView.refresh()
    }
}

// MARK: - TerminalViewDelegate

extension PaneModel: TerminalViewDelegate {
    func terminalView(_ view: TerminalView, send data: Data) {
        // While the install question is up, Return and Escape answer it.
        if case .offer = status {
            if data == Data([0x0D]) { acceptOffer() } else if data == Data([0x1B]) { declineOffer() }
            return
        }
        if shellState == .running { backend?.type(data) }
    }

    func terminalView(_ view: TerminalView, paste text: String) {
        if shellState == .running, let data = engine?.encode(paste: text) { backend?.type(data) }
    }

    func terminalView(_ view: TerminalView, didResizeTo columns: Int, rows: Int, cellWidth: Int, cellHeight: Int) {
        grid = (columns, rows, cellWidth, cellHeight)
        engine?.resize(columns: columns, rows: rows, cellWidth: cellWidth, cellHeight: cellHeight)
        if shellState == .running {
            var request = size
            request.op = "resize"
            backend?.send(request)
        }
        kick()
        terminalView.refresh()
    }

    func terminalViewFocusChanged(_ view: TerminalView, focused: Bool) {
        if shellState == .running, let data = engine?.encode(focused: focused) { backend?.type(data) }
    }
}

extension RGB {
    init?(hex: String) {
        let s = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return nil }
        self.init(r: UInt8(v >> 16 & 0xff), g: UInt8(v >> 8 & 0xff), b: UInt8(v & 0xff))
    }
}

#if DEBUG
/// Debug aid: SWIFTTY_AUTORUN="cmd1;;cmd2" runs commands through the prompt's
/// submit path in the first pane that is ready.
@MainActor
enum DebugAutorun {
    static var queue: [String]? = ProcessInfo.processInfo.environment["SWIFTTY_AUTORUN"]?
        .components(separatedBy: ";;").filter { !$0.isEmpty }
    static weak var owner: PaneModel?
    static var busy = false

    static func next(for pane: PaneModel) {
        guard var q = queue, !q.isEmpty, !busy else { return }
        if owner == nil { owner = pane }
        guard owner === pane, pane.shellState == .prompt else { return }
        busy = true
        pane.terminalView.window?.makeKeyAndOrderFront(nil)
        let cmd = q.removeFirst()
        queue = q
        // "view!" opens the last block's whole output, as Show All does.
        if cmd == "view!" {
            pane.viewing = pane.lastFinished
            busy = false
            return
        }
        Task {
            try? await Task.sleep(for: .milliseconds(400))
            // "zsh!line" runs the line in the shell, as ⌘Return does; "cycle!line" presses ⌥Tab on it first.
            let inShell = cmd.hasPrefix("zsh!")
            let cycle = cmd.hasPrefix("cycle!")
            let line = inShell ? String(cmd.dropFirst(4)) : cycle ? String(cmd.dropFirst(6)) : cmd
            let run = {
                pane.submit(line, inShell: inShell) { accepted in
                    busy = false
                    // Refused (no such program): leave it in the prompt, as typing it would.
                    if !accepted { pane.promptText = line }
                    if pane.shellState == .prompt { next(for: pane) }
                }
            }
            if cycle { pane.plan(line, cycle: true) { _ in run() } } else { run() }
        }
    }
}
#endif
