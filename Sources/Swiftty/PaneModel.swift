import AppKit
import Observation
import os
import TerminalKit

/// The command that is running now.
struct CommandRecord: Identifiable, Hashable {
    var id = UUID()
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
        /// The backend's size; nil when the file couldn't be asked for it.
        var bytes: Int?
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

    /// Where the keyboard belongs in the pane.
    enum FocusTarget: Equatable {
        case document      // the file open in the editor or the viewer
        case fileBrowser   // the file browser's list
        case output        // a block's whole output
        case variables     // the variables list's filter
        case prompt
        case terminal      // the running program
        case none          // nothing in the pane takes typing (it is connecting, or its backend is gone)
    }

    /// The terminal's size, in cells and in the pixels a cell takes.
    struct Grid: Equatable {
        var columns: Int
        var rows: Int
        var cellWidth = 0
        var cellHeight = 0

        /// What a terminal is when nothing says otherwise: a tab has this until its view is
        /// laid out, so it can connect and run commands before it has ever been shown.
        static let standard = Grid(columns: 80, rows: 24)
        /// The smallest grid a pane is given, however little room it has.
        static let smallest = Grid(columns: 20, rows: 5)
    }

    /// Called once when the tab should close (`exit`, or the ssh it was opened for ended).
    @ObservationIgnored var onExit: (() -> Void)?
    /// Called when `ssh host` was run as Swiftty's own command: the person is to be walked
    /// through connecting to that host (as typed: `host`, `user@host`, `user@host:port`).
    @ObservationIgnored var onConnect: ((String) -> Void)?
    /// Called to show a file in a pane of its own beside this one (the file browser's "open beside").
    @ObservationIgnored var onOpenBeside: ((OpenDocument) -> Void)?
    /// The pane is there for one file (it was opened beside another pane to show it): it
    /// goes when the file is closed.
    @ObservationIgnored private var isForFile = false
    /// The file such a pane is there for, until the pane can show it (a server's file is
    /// brought over by the server's backend, which has to be reached first).
    @ObservationIgnored private var fileToShow: OpenDocument?

    private(set) var status: Status = .starting {
        didSet {
            guard status != oldValue else { return }
            Self.log.debug("status: \(String(describing: self.status), privacy: .public)")
            // What a line would do depends on whether the backend is there to say.
            prompt.refreshPlan()
            // The file a pane was opened for, once its machine is reached. (Not reached, the
            // pane says why and stays, as any tab that couldn't connect does.)
            if status == .live, let document = fileToShow {
                fileToShow = nil
                if isRemote { open(document) } else { isForFile = false }
            }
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
    /// The commands that run minimised: the chips on the shelf above the prompt.
    private(set) var jobs: [ShelfJob] = []
    /// The server's ports that are reachable on this Mac: chips on the shelf, too.
    private(set) var forwards: [PortForward] = []
    /// The question a clicked link asks, while it is asked (see `clicked`).
    var linkQuestion: LinkQuestion?
    /// True while the backend is asked to give the running program a tab of its own.
    private var minimising = false
    /// True while the backend is asked to bring a minimised program back to the pane's tab.
    private var restoring = false
    /// Whether there is anything for the shelf above the prompt to show.
    var hasShelf: Bool { !jobs.isEmpty || !forwards.isEmpty }
    /// True while something runs in the pane, shown or minimised (closing it would end that).
    var isBusy: Bool { running != nil || jobs.contains(where: \.isRunning) }
    /// Rows the live block shows for the running command: those it has written so far,
    /// which its terminal knows. (It isn't a property the pane sets: whoever reads it is
    /// told when the program has written, see `noteScreen`, and asks again.)
    var liveRows: Int {
        access(keyPath: \.liveRows)
        return engine?.writtenRows ?? 1
    }
    /// True once the backend runs on the other machine (not just ssh in a local tab).
    private(set) var isRemote = false
    /// ⇧⌘E: the environment list is showing.
    var showingEnvironment = false
    /// The block whose whole output is open in the output viewer.
    var viewing: CommandBlock? { didSet { if viewing == nil { findsInViewing = false } } }
    /// The output viewer opens with its find bar up ("Find in Output…").
    private(set) var findsInViewing = false

    /// Open a block's whole output in the output viewer.
    func show(_ block: CommandBlock) {
        viewing = block
    }

    /// Find in a block's output: the whole of it opens in the output viewer, ready to type
    /// what to look for.
    func find(in block: CommandBlock) {
        viewing = block
        findsInViewing = true
    }
    /// The file open in the built-in editor or viewer (`edit`, `view`).
    private(set) var session: DocumentSession?
    /// The file browser, while it is open (`browse`, or a click on the folder pill).
    private(set) var browser: FileBrowser?

    var cwd: String { context.cwd }
    var usesNativePrompt: Bool { !isAlternateScreen }
    var displayMode: DisplayMode { usesNativePrompt ? .blocks : .terminal }
    var lastFinished: CommandBlock? { blocks.last }

    /// The command line: its text, its completions, where ↑ has got to. The pane's own, so
    /// they are the same whichever view shows them.
    @ObservationIgnored private(set) lazy var prompt = PromptController(history: history, tab: PromptController.Tab(
        plan: { [weak self] text, cycle in await self?.plan(text, cycle: cycle) ?? ShellPlan() },
        submit: { [weak self] text, way, done in
            guard let self else { done(false); return }
            self.submit(text, inShell: way == .inShell, asProgram: way == .asProgram, done: done)
        },
        shell: { [weak self] in
            self?.shell ?? ShellSnapshot(cwd: "/", home: NSHomeDirectory(), isLocal: true, lastExitCode: nil, environment: [:])
        },
        files: { [weak self] in self?.files ?? .local },
        engine: { PluginRegistry.shared.engine },
        clear: { [weak self] in self?.clearScreen() }))

    /// What is on the command line. Setting it puts other text there (see `PromptController.setText`).
    var promptText: String {
        get { prompt.text }
        set { prompt.setText(newValue) }
    }

    /// Return in the prompt, and Shell › Run in zsh (⌘Return, `inShell`): run what is on the
    /// command line.
    func submitPrompt(inShell: Bool = false) {
        prompt.submit(inShell: inShell)
    }

    /// Where the keyboard belongs now. The views that can hold it read this (through the
    /// window, see `WindowState.focusTarget(of:)`) and take it themselves when it is theirs.
    var focusTarget: FocusTarget {
        Self.focusTarget(fileOpen: session != nil, browsingFiles: browser != nil, viewingOutput: viewing != nil,
                         showingVariables: showingEnvironment, isRunning: shellState == .running, status: status)
    }

    nonisolated static func focusTarget(fileOpen: Bool, browsingFiles: Bool, viewingOutput: Bool, showingVariables: Bool,
                                        isRunning: Bool, status: Status) -> FocusTarget {
        // What is open over the pane, topmost first (the order ⌘W closes them in).
        if fileOpen { return .document }
        if browsingFiles { return .fileBrowser }
        if viewingOutput { return .output }
        if showingVariables { return .variables }
        // A running program has the keys: also the ssh that connects, which may ask for a password.
        if isRunning { return .terminal }
        switch status {
        case .starting, .live: return .prompt
        case .connecting, .offer, .failed: return .none
        }
    }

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
    @ObservationIgnored private let history: CommandHistory
    @ObservationIgnored private(set) var grid = Grid.standard
    /// Why the running command has no terminal, when one couldn't be made for it.
    @ObservationIgnored private var engineProblem: String?
    /// The backend being copied to the tab's machine, while it is.
    @ObservationIgnored private var installing: Task<Void, Never>?
    /// The backend being removed from the tab's machine (`exit --remove-backend`).
    @ObservationIgnored private var removing: Task<Void, Never>?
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
    /// The height kept clear of terminal rows in blocks mode: the list's padding and a live
    /// block's own, around the rows.
    static let liveBlockChrome: CGFloat = 40
    /// The room above and below the grid of a full-screen program.
    static let fullScreenInset: CGFloat = 10

    /// What happens in a pane, in Console.
    private static let log = Logger.swiftty("pane")

    /// - Parameters:
    ///   - destination: what ssh is given to reach the tab's machine; nil for this Mac.
    ///   - history: where the commands that are run are remembered; the machine's own when nil.
    init(cwd: String? = nil, ssh destination: String? = nil, hostName: String = "", history: CommandHistory? = nil) {
        startDirectory = cwd
        self.history = history ?? CommandHistories.shared.of(machine: destination.map { "ssh:" + $0 } ?? HostModel.localId)
        self.destination = destination
        self.hostName = hostName.isEmpty ? (destination ?? "") : hostName
        remote = destination == nil ? .none : .waiting
        terminalView = TerminalView()
        terminalView.terminalDelegate = self
        terminalView.sizesGridToBounds = false
        // The view is told the size the tab starts with, and tells the pixels a cell takes.
        terminalView.setGrid(columns: grid.columns, rows: grid.rows)
        terminalView.onAppearanceChange = { [weak self] in self?.applyTheme() }
        terminalView.onLinkClick = { [weak self] in self?.clicked($0) }
        configureTerminalView()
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
                self.prompt.insert(text)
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
        let own = OwnConnection()
        let connection = BackendConnection(on: link) { [weak self] event in
            if let self, let connection = own.connection { self.heard(event, from: connection) }
        }
        own.connection = connection
        connection.send(BackendRequest(op: "init", cwd: cwd, lang: Backend.language, local: machine == HostModel.localId ? true : nil))
        return connection
    }

    /// Lets a connection's listener say which connection it is the listener of (the
    /// connection is made with its listener, so the listener can't be made knowing it).
    /// Both are the main actor's.
    @MainActor private final class OwnConnection { weak var connection: BackendConnection? }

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
            // Nothing is reached through a backend that is gone.
            forwards.forEach { $0.stop() }
            forwards = []
            // A program that was running goes with the backend: what it had printed stays.
            if let record = running {
                var block = endTerminal(of: record, exitCode: -1)
                block.note = BlockNote(symbol: "bolt.horizontal", text: isRemote ? "The connection ended while this was running." : "Swiftty's backend stopped while this was running.", isError: true)
                blocks.append(block)
                engineProblem = nil
            }
            running = nil
            shellState = .prompt
            configureTerminalView()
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
        // Another folder can hold another `./script`, another PATH another program.
        prompt.refreshPlan()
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
        connectIfWaiting()
    }

    /// A tab for another machine, once this Mac's backend is up: run the ssh that connects.
    private func connectIfWaiting() {
        guard remote == .waiting, case .connecting = status, shellState == .prompt, backend != nil, let destination else { return }
        remote = .detecting
        detectOutput = Data()
        execute(SSH.detectCommand(destination), shown: "ssh " + destination)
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
        // (An upload under way is ended: its ssh is told to stop.)
        installing?.cancel()
        installing = nil
        removing?.cancel()
        removing = nil
        // What runs minimised goes with the tab.
        jobs.forEach { $0.hangUp() }
        jobs = []
        forwards.forEach { $0.stop() }
        forwards = []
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

    /// The program wrote to its terminal: how the pane shows it follows (as a full screen
    /// or as a block), and the block may have other rows to show.
    private func noteScreen() {
        guard let engine else { return }
        let alt = engine.isAlternateScreen
        if alt != isAlternateScreen {
            isAlternateScreen = alt
            configureTerminalView()
        }
        withMutation(keyPath: \.liveRows) {}
    }

    // MARK: Another machine

    /// The connecting ssh ended: it said what the machine is.
    private func connected(code: Int32) {
        guard let destination else { return }
        guard code == 0 else {
            // What ssh said stays in its block. Local Network privacy only shows as "No
            // route to host" there, so the system is asked whether that was it.
            remote = .none
            let hostName = hostName
            Task { [weak self] in
                let denied = await LocalNetwork.isDenied(toward: destination)
                self?.cannotReach(denied ? LocalNetwork.advice(for: hostName) : "Couldn't connect to \(hostName).")
            }
            return
        }
        machine = SSH.machine(in: detectOutput)
        guard let machine, let platform = machine.platform, let binary = Backend.binary(for: platform) else {
            // A machine Swiftty has no backend for: its own shell, in the tab.
            plainSSH()
            return
        }
        if machine.has(binary) {
            startRemoteBackend()
        } else if !machine.installed.isEmpty {
            // It has the backend of another build: replace it (the user said yes once).
            install(binary, on: destination)
        } else {
            status = .offer(Offer(host: hostName, system: machine.description, bytes: Self.size(of: binary)))
        }
    }

    /// How large a file is; nil (and said in Console) when it can't be asked.
    private static func size(of file: URL) -> Int? {
        do {
            return try file.resourceValues(forKeys: [.fileSizeKey]).fileSize
        } catch {
            log.error("The size of \(file.lastPathComponent, privacy: .public) couldn't be read: \(String(describing: error), privacy: .public)")
            return nil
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
        installing?.cancel()
        installing = Task { [weak self] in
            let problem = await SSH.install(binary, on: destination)
            // (Cancelled: the tab closed meanwhile, and there is nothing left to say it in.)
            guard let self, !Task.isCancelled, self.backend != nil else { return }
            self.installing = nil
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

    /// The tab couldn't get to its machine, or lost the ssh that was its machine's shell.
    /// It stays that machine's tab: it says why in place of the prompt and runs nothing
    /// more, here or there. (This Mac's backend, which ran the ssh, is let go.)
    private func cannotReach(_ why: String) {
        guard backend != nil else { return } // the tab closed meanwhile
        remote = .none
        backend?.close()
        backend = nil
        status = .failed(why)
    }

    /// Fall back to the machine's own shell: plain ssh, running in this Mac's tab.
    private func plainSSH() {
        guard let destination else { return }
        remote = .plainSSH
        status = .live
        execute([SSH.executable] + SSH.options(interactive: true) + ["--", destination], shown: "ssh " + destination)
    }

    // MARK: Running commands

    /// The terminal's size, as a request says it.
    private var size: BackendRequest {
        BackendRequest(op: "", cols: grid.columns, rows: grid.rows,
                       xpx: grid.columns * grid.cellWidth, ypx: grid.rows * grid.cellHeight)
    }

    /// How a line would run.
    /// - Parameter cycle: first move on to the next thing the command's name means (⌥Tab).
    func plan(_ text: String, cycle: Bool = false) async -> ShellPlan {
        guard status == .live, let backend, !text.trimmingCharacters(in: .whitespaces).isEmpty else { return ShellPlan() }
        return await backend.ask(BackendRequest(op: cycle ? "cycle" : "plan", text: text))?.plan ?? ShellPlan()
    }

    /// Run a line. `done` hears false when it didn't run (it can't as it is; the prompt says why).
    /// - Parameters:
    ///   - inShell: hand the whole line to the real shell, whatever it is (⌘Return).
    ///   - remembered: the line goes into the history, as one that was typed does.
    func submit(_ text: String, inShell: Bool = false, asProgram: Bool = false, remembered: Bool = true, done: (@MainActor (Bool) -> Void)? = nil) {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // While a file is open over the pane nothing runs: opening another would drop what was typed into it.
        guard status == .live, shellState == .prompt, session == nil, browser == nil, let backend else { done?(false); return }
        guard !line.isEmpty else { done?(true); return }
        var request = size
        request.op = "run"
        request.text = line
        request.shell = inShell
        request.program = asProgram ? true : nil
        backend.request(request) { [weak self] message in
            guard let self, let message else { done?(false); return }
            switch message.result {
            case "started":
                if remembered { self.history.add(line) }
                self.began(CommandRecord(command: line, startedAt: Date(), viaShell: message.viaShell == true ? self.context.shellName : nil))
            case "note":
                if remembered { self.history.add(line) }
                if let said = message.note { self.note(line, BlockNote(said)) }
            case "variables":
                if remembered { self.history.add(line) }
                self.showingEnvironment = true
                self.note(line, BlockNote(symbol: "list.bullet.rectangle", text: "\(self.context.environment.count) variables"))
            case "clear":
                if remembered { self.history.add(line) }
                self.clearScreen()
                self.atPrompt()
            case "connect":
                // `ssh host`, as Swiftty's own command: a tab on that host, by way of the
                // sheet that connects.
                if remembered { self.history.add(line) }
                guard let host = message.path else { break }
                self.note(line, BlockNote(symbol: "server.rack", text: "Connect to \(host) in a tab of its own"))
                self.onConnect?(host)
            case "browse":
                // The file browser opens over the pane, on the tab's folder.
                if remembered { self.history.add(line) }
                if let path = message.path { self.browse(path) }
            case "edit", "view":
                // Swiftty's own editor and viewer open over the pane.
                if remembered { self.history.add(line) }
                guard let path = message.path else { break }
                let shown = self.shell.abbreviated(path)
                let viewing = message.result == "view"
                self.open(viewing
                    ? .viewing(path: path, shownPath: shown, text: message.out, size: message.size ?? 0)
                    : OpenDocument(path: path, shownPath: shown, text: message.out ?? "", isNew: message.out == nil,
                                   size: message.size ?? 0, mode: .edit))
                self.note(line, BlockNote(symbol: viewing ? "eye" : "square.and.pencil", text: shown))
            case "exit":
                if remembered { self.history.add(line) }
                if message.removeBackend == true, self.isRemote, let destination = self.destination {
                    self.removeBackend(from: destination, line: line)
                } else {
                    self.leave()
                }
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

    /// `exit`: the pane is done.
    private func leave() {
        let onExit = self.onExit
        self.onExit = nil
        onExit?()
    }

    /// `exit --remove-backend`: Swiftty's backend goes from the machine, then the pane. The
    /// machine's other tabs keep the backend they run on (the system holds a removed program
    /// until it ends); the next tab that connects there is asked about installing it again.
    private func removeBackend(from destination: String, line: String) {
        status = .connecting("Removing Swiftty's backend from \(hostName)…")
        removing?.cancel()
        removing = Task { [weak self] in
            let problem = await SSH.removeBackend(from: destination)
            // (Cancelled: the tab closed meanwhile, and there is nothing left to say it in.)
            guard let self, !Task.isCancelled, self.backend != nil else { return }
            self.removing = nil
            self.status = .live
            if let problem {
                self.note(line, BlockNote(symbol: "exclamationmark.triangle",
                                          text: "Couldn't remove the backend from \(self.hostName): \(problem)", isError: true))
            } else {
                self.leave()
            }
        }
    }

    /// Run the ssh program in this pane, to a host the person chose not to open in a tab
    /// of its own.
    func runSSH(to destination: String) {
        guard status == .live, shellState == .prompt, session == nil, browser == nil else { return }
        execute([SSH.executable, "--", destination], shown: "ssh " + destination)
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
                self.note(shown, BlockNote(message.note ?? BackendNote(kind: "error", text: "Couldn't start ssh", error: true)))
                if self.remote == .none {
                    self.status = .live // `ssh host` typed in a tab of this Mac's
                } else {
                    self.cannotReach("Couldn't connect to \(self.hostName).")
                }
            }
        }
    }

    /// A block for something that ran no program.
    private func note(_ line: String, _ note: BlockNote) {
        blocks.append(CommandBlock(id: UUID(), command: line, output: StyledText(),
                                   exitCode: note.isError ? 1 : 0, note: note))
        atPrompt()
    }

    /// A fresh terminal for a command, the size of the pane's grid.
    private func makeEngine() throws -> TerminalEngine {
        let engine = try TerminalEngine(columns: grid.columns, rows: grid.rows)
        engine.resize(columns: grid.columns, rows: grid.rows, cellWidth: grid.cellWidth, cellHeight: grid.cellHeight)
        listen(to: engine)
        applyTheme(to: engine)
        return engine
    }

    /// What a terminal has to say reaches the pane: the terminal is the running command's.
    private func listen(to engine: TerminalEngine) {
        engine.onTitleChanged = { [weak self] t in self?.title = t }
        engine.onBell = { NSSound.beep() }
        // Programs ask the terminal things (cursor position, colors): answer them.
        engine.onReply = { [weak self] data in self?.backend?.type(data) }
    }

    /// The backend started a program: it gets a terminal of its own.
    private func began(_ record: CommandRecord) {
        do {
            engine = try makeEngine()
            engineProblem = nil
        } catch {
            // The program runs all the same, with nothing to show what it prints: its block says so.
            engine = nil
            engineProblem = String(describing: error)
            Self.log.error("No terminal for \(record.command, privacy: .public): \(String(describing: error), privacy: .public)")
        }
        terminalView.engine = engine
        withMutation(keyPath: \.liveRows) {}
        running = record
        shellState = .running
        if pluginsKnow, remote == .none || remote == .switching { PluginRegistry.shared.emit(.commandStarted(command: record.command), in: pluginTab) }
        configureTerminalView()
    }

    /// What the running program's terminal holds becomes a block's text, and the terminal
    /// goes (with the full screen, if the program had it).
    private func endTerminal(of record: CommandRecord, exitCode: Int32) -> CommandBlock {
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
        var block = CommandBlock(id: record.id, command: record.command, output: output, exitCode: exitCode,
                                 duration: Date().timeIntervalSince(record.startedAt), viaShell: record.viaShell)
        block.lostStart = lostStart
        return block
    }

    /// The program ended: its terminal becomes a block.
    private func finished(code: Int32) {
        guard let record = running else { return }
        var block = endTerminal(of: record, exitCode: code)

        let phase = remote
        Self.log.debug("finished: code \(code), \(block.output.lineCount) lines, while \(String(describing: phase), privacy: .public)")
        // Connecting quietly leaves no block behind; only a failed attempt shows what ssh said.
        if !(phase == .detecting && code == 0) {
            if let engineProblem {
                block.note = BlockNote(symbol: "exclamationmark.triangle", text: "Swiftty couldn't make a terminal for this command, so what it printed isn't shown (\(engineProblem)).",
                                       isError: true)
            }
            blocks.append(block)
        }
        engineProblem = nil
        running = nil
        shellState = .prompt
        configureTerminalView()
        if pluginsKnow, phase == .none || phase == .switching {
            pluginTab.snapshot = shell
            PluginRegistry.shared.emit(.commandFinished(command: record.command, exitCode: Int(code),
                                                        seconds: Date().timeIntervalSince(record.startedAt)), in: pluginTab)
        }
        switch phase {
        case .detecting:
            connected(code: code)
        case .plainSSH:
            // A tab that was the other machine's shell goes with it. When ssh failed, it
            // stays to show why.
            if code == 0, let onExit {
                remote = .none
                self.onExit = nil
                onExit()
            } else {
                cannotReach("The connection to \(hostName) ended.")
            }
        default:
            atPrompt()
        }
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
        submit(line, remembered: false)
    }

    /// Shell › Browse Files (⌘B): the file browser on the tab's folder, as `browse` opens it
    /// (and as a click on the folder pill does); with the browser open, it closes.
    func toggleBrowser() {
        if let browser {
            browser.close()
        } else {
            submit("browse", remembered: false)
        }
    }

    /// Whether Browse Files has something to do: a browser to close, or a prompt that would take `browse`.
    var canToggleBrowser: Bool {
        browser != nil || (status == .live && shellState == .prompt && session == nil)
    }

    /// Open the file browser on a folder of the tab's machine. Looking around in it leaves
    /// the shell where it is; "Go Here" makes the folder being looked at the shell's own.
    private func browse(_ folder: String) {
        browser = FileBrowser(folder: folder, tab: FileBrowser.Tab(
            list: { [weak self] folder in
                await self?.backend?.ask(BackendRequest(op: "list", dir: folder, limit: 5000))?.entries?
                    .map { DirectoryEntry(name: $0.n, isDirectory: $0.d, isExecutable: $0.x) }
            },
            goTo: { [weak self] folder in
                guard let self, let note = await self.backend?.ask(BackendRequest(op: "cd", path: folder))?.note else { return "The tab is gone" }
                if note.error { return note.text }
                // Where the shell went, as one line of the tab's history.
                self.note("browse", BlockNote(symbol: "folder", text: self.shell.abbreviated(folder)))
                return nil
            },
            view: { [weak self] file in
                guard let self else { return "The tab is gone" }
                switch await self.document(at: file) {
                case .success(let document): self.open(document)
                case .failure(let problem): return problem.why
                }
                return nil
            },
            viewBeside: { [weak self] file in
                guard let self else { return "The tab is gone" }
                switch await self.document(at: file) {
                case .success(let document): self.onOpenBeside?(document)
                case .failure(let problem): return problem.why
                }
                return nil
            },
            close: { [weak self] in self?.browser = nil },
            home: context.home, isRemote: isRemote, machineName: isRemote ? hostName : "This Mac"))
    }

    /// A file of the tab's machine, as the viewer shows it; or why it can't be shown.
    private func document(at file: String) async -> Result<OpenDocument, CopyFailure> {
        guard let reply = await backend?.ask(BackendRequest(op: "open", path: file)) else { return .failure(CopyFailure(why: "The tab is gone")) }
        guard reply.result == "view", let path = reply.path else { return .failure(CopyFailure(why: reply.note?.text ?? "Can't open that")) }
        return .success(.viewing(path: path, shownPath: shell.abbreviated(path), text: reply.out, size: reply.size ?? 0))
    }

    /// Be a pane for one file: show it, and go when it is closed. (Asked of a pane that
    /// was just made, beside the one whose file browser the file was chosen in.)
    func show(_ document: OpenDocument) {
        isForFile = true
        // This Mac's files are read where they are. A server's are brought over by its
        // backend: the file waits until the pane has reached it.
        if destination == nil { open(document) } else { fileToShow = document }
    }

    /// Open a file in the editor or the viewer, in the pane's place.
    private func open(_ document: OpenDocument) {
        session = DocumentSession(document, tab: DocumentSession.Tab(
            write: { [weak self] text, path in
                guard let self else { return "The tab is gone" }
                return await self.write(text, to: path)
            },
            localFile: { [weak self] document, progress in
                guard let self else { throw CopyFailure(why: "The tab is gone.") }
                return try await self.localFile(for: document, progress: progress)
            },
            discardCopy: { [weak self] in self?.discardCopy(of: $0) },
            close: { [weak self] in
                guard let self else { return }
                self.session = nil
                // A pane that was there for the file is done.
                if self.isForFile, let onExit = self.onExit {
                    self.onExit = nil
                    onExit()
                }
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

    /// Why a server's file couldn't be brought over for the viewer.
    struct CopyFailure: LocalizedError {
        var why: String
        var errorDescription: String? { why }
    }

    /// Where the viewer can read a file from: the file itself for a tab on this Mac; for a
    /// tab on a server, a copy brought over piece by piece. Throws a `CopyFailure` that says
    /// why when that didn't work (and `CancellationError` when it was called off).
    func localFile(for document: OpenDocument, progress: @escaping @MainActor (Double) -> Void) async throws -> URL {
        guard isRemote else { return URL(fileURLWithPath: document.path) }
        guard let backend else { throw CopyFailure(why: "The connection to \(hostName) is gone.") }
        let folder = Self.copies.appendingPathComponent(document.id.uuidString, isDirectory: true)
        let copy = folder.appendingPathComponent(document.name)
        do {
            let file: FileHandle
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                FileManager.default.createFile(atPath: copy.path, contents: nil)
                file = try FileHandle(forWritingTo: copy)
            } catch {
                throw CopyFailure(why: "There is nowhere on this Mac to put the copy: \(error.localizedDescription)")
            }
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
                    guard let reply else { throw CopyFailure(why: "The connection to \(hostName) ended while the file was coming over.") }
                    guard reply.result == "bytes", let bytes = reply.bytes else {
                        throw CopyFailure(why: reply.note?.text ?? "\(hostName) didn't hand the file over.")
                    }
                    if bytes.isEmpty { break fetching }
                    do {
                        try file.write(contentsOf: bytes)
                    } catch {
                        throw CopyFailure(why: "The copy couldn't be written on this Mac: \(error.localizedDescription)")
                    }
                    offset += Int64(bytes.count)
                    // A short piece is the file's last.
                    if Int64(bytes.count) < piece { break fetching }
                }
                progress(document.size > 0 ? min(Double(offset) / Double(document.size), 1) : 0)
            }
            progress(1)
            return copy
        } catch {
            // Nothing half brought over is left behind.
            do {
                try FileManager.default.removeItem(at: folder)
            } catch {
                Self.log.error("A copy that wasn't finished couldn't be removed: \(String(describing: error), privacy: .public)")
            }
            throw error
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
            terminalView.contentInsets = NSEdgeInsets(top: Self.fullScreenInset, left: Self.outputInset,
                                                      bottom: Self.fullScreenInset, right: Self.outputInset)
            terminalView.backgroundOverride = .textBackgroundColor
            terminalView.forwardsScrolling = false
        }
        // The cursor is the running program's: there is none to show at the prompt.
        terminalView.showsCursor = shellState == .running || isAlternateScreen
        // A live block shows the rows the command has written so far, and grows with its
        // output instead of being a screenful of blank rows.
        terminalView.showsWrittenRowsOnly = displayMode == .blocks
        terminalView.refresh()
    }

    /// The grid that fits in the room a pane has for its terminal (the room above the
    /// prompt bar in blocks mode, the whole pane for a full-screen program), given the
    /// size of a cell. Nil when there is nothing to go by yet.
    static func grid(fitting viewport: CGSize, cell: CGSize, mode: DisplayMode) -> (columns: Int, rows: Int)? {
        guard cell.width > 0, cell.height > 0, viewport.width > 0, viewport.height > 0 else { return nil }
        let columns = Int((viewport.width - outputInset * 2) / cell.width)
        let chrome = mode == .blocks ? liveBlockChrome : fullScreenInset * 2
        let rows = Int((viewport.height - chrome) / cell.height)
        return (max(columns, Grid.smallest.columns), max(rows, Grid.smallest.rows))
    }

    /// The pane's view was laid out: size the terminal grid from the room it has.
    func layout(viewport: CGSize) {
        guard let fitting = Self.grid(fitting: viewport, cell: terminalView.cellSize, mode: displayMode) else { return }
        terminalView.setGrid(columns: fitting.columns, rows: fitting.rows)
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

    /// Whether the running program can be minimised now. (Not the ssh that connects a tab
    /// to its machine, which the tab waits for; and not a program that has no terminal.)
    var canMinimise: Bool {
        shellState == .running && status == .live && !minimising && engine != nil
            && (remote == .none || remote == .switching)
    }

    /// Take the running program off the pane and put it on the shelf: it goes on as it
    /// was, on the terminal it has, and the pane is at its prompt again.
    func minimise() {
        guard canMinimise, let record = running, let engine, let backend else { return }
        let job = ShelfJob(record, engine: engine)
        job.onLinkClick = { [weak self] in self?.clicked($0) }
        minimising = true
        let own = backend.detachProgram(onEvent: { [weak job] event in job?.heard(event) }) { [weak self] moved in
            guard let self else { return }
            self.minimising = false
            // (Not moved: the program ended first, and has its block already.)
            guard moved, self.running?.id == record.id else { job.hangUp(); return }
            self.engine = nil
            self.terminalView.engine = nil
            self.title = ""
            self.isAlternateScreen = false
            self.running = nil
            self.shellState = .prompt
            self.configureTerminalView()
            self.jobs.append(job)
            self.atPrompt()
        }
        job.adopt(own)
    }

    /// Whether a minimised command can come back into the pane now: it still runs, and
    /// the pane is at its prompt with nothing open over it.
    func canRestore(_ job: ShelfJob) -> Bool {
        job.isRunning && status == .live && shellState == .prompt && !restoring && session == nil && browser == nil && backend != nil
    }

    /// Bring a minimised command back into the pane: it is the running command again, on
    /// the terminal it had all along, shown as the live block (or full screen).
    func restore(_ job: ShelfJob) {
        guard canRestore(job), let backend else { return }
        restoring = true
        job.moveProgram(to: backend) { [weak self] moved in
            guard let self else { return }
            self.restoring = false
            // (Not moved: the program ended first, and its chip says so.)
            guard moved else { return }
            job.release()
            self.jobs.removeAll { $0 === job }
            let engine = job.engine
            self.listen(to: engine)
            self.applyTheme(to: engine)
            self.engine = engine
            self.engineProblem = nil
            self.terminalView.engine = engine
            self.running = CommandRecord(id: job.id, command: job.command, startedAt: job.startedAt)
            self.shellState = .running
            // The terminal is the size of the pane again, and the program is told.
            engine.resize(columns: self.grid.columns, rows: self.grid.rows, cellWidth: self.grid.cellWidth, cellHeight: self.grid.cellHeight)
            var request = self.size
            request.op = "resize"
            backend.send(request)
            self.isAlternateScreen = engine.isAlternateScreen
            self.configureTerminalView()
            self.noteScreen()
        }
    }

    /// Make the port a link names on the tab's server reachable on this Mac (through the
    /// forward that is up for it, when one is), and open the link there.
    func openForwarded(_ link: URL) {
        guard isRemote, let backend, let target = PortForward.target(of: link) else { return }
        if let forward = forwards.first(where: { $0.carries(link) }) {
            NSWorkspace.shared.open(forward.local(link) ?? link)
            return
        }
        let forward = PortForward(host: target.host, port: target.port, through: backend)
        forwards.append(forward)
        Task {
            // (Stopped meanwhile: it is off the shelf, and nothing is opened.)
            let listening = await forward.start()
            guard forwards.contains(where: { $0 === forward }) else { forward.stop(); return }
            if listening, let local = forward.local(link) {
                NSWorkspace.shared.open(local)
            } else {
                stop(forward)
                note("", BlockNote(symbol: "exclamationmark.triangle", text: "This Mac has no port to reach \(forward.target) through.", isError: true))
            }
        }
    }

    /// Stop forwarding a port: its chip goes, and the connections through it end.
    func stop(_ forward: PortForward) {
        forward.stop()
        forwards.removeAll { $0 === forward }
    }

    /// Take a minimised command off the shelf. One that still runs is ended, as closing
    /// its terminal would end it.
    func remove(_ job: ShelfJob) {
        job.hangUp()
        jobs.removeAll { $0 === job }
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
        // (The view's appearance is the app's until it is in a window, and its window's after.)
        engine.useTheme(dark: terminalView.effectiveAppearance.isDark)
        terminalView.refresh()
    }
}

extension TerminalEngine {
    /// Use Swiftty's colors, light or dark.
    func useTheme(dark: Bool) {
        setDefaultColors(
            foreground: RGB(hex: TerminalTheme.foreground(dark: dark)),
            background: RGB(hex: TerminalTheme.background(dark: dark)),
            cursor: RGB(hex: TerminalTheme.foreground(dark: dark)),
            palette: Dictionary(uniqueKeysWithValues: (dark ? TerminalTheme.darkPalette : TerminalTheme.lightPalette)
                .enumerated().compactMap { i, hex in RGB(hex: hex).map { (i, $0) } }))
    }
}

// MARK: - TerminalViewDelegate

extension PaneModel: TerminalViewDelegate {
    func terminalView(_ view: TerminalView, send data: Data) {
        if shellState == .running { backend?.type(data) }
    }

    func terminalView(_ view: TerminalView, paste text: String) {
        if shellState == .running, let data = engine?.encode(paste: text) { backend?.type(data) }
    }

    func terminalView(_ view: TerminalView, didResizeTo columns: Int, rows: Int, cellWidth: Int, cellHeight: Int) {
        grid = Grid(columns: columns, rows: rows, cellWidth: cellWidth, cellHeight: cellHeight)
        engine?.resize(columns: columns, rows: rows, cellWidth: cellWidth, cellHeight: cellHeight)
        if shellState == .running {
            var request = size
            request.op = "resize"
            backend?.send(request)
        }
        // (The rows may hold other lines now.)
        withMutation(keyPath: \.liveRows) {}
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
