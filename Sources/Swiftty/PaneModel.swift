import AppKit
import Observation
import TerminalKit

/// The command that is running now.
struct CommandRecord: Identifiable, Hashable {
    let id = UUID()
    var command: String
    var startedAt: Date
    /// True when the line was handed to zsh.
    var viaZsh = false
}

/// What Swiftty itself has to say about a command (a builtin's result, or why it didn't run).
struct BlockNote: Hashable {
    var symbol: String
    var text: String
    var isError = false
}

/// A finished command: its own native view in the block list.
struct CommandBlock: Identifiable, Hashable {
    let id: UUID
    var command: String
    var output: StyledText
    var exitCode: Int32?
    var duration: TimeInterval?
    var viaZsh = false
    var note: BlockNote?

    var failed: Bool { (exitCode ?? 0) != 0 }
}

/// One terminal. Swiftty is the shell: it keeps the folder and the environment, reads
/// the command line itself and starts each program on its own pseudo-terminal. The
/// engine reads what programs print, and the command blocks are built from it.
@MainActor
@Observable
final class PaneModel {
    enum Status: Equatable {
        case starting   // reading the user's environment
        case live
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

    /// Called once when the tab should close (`exit`, or the command it was opened for ended).
    @ObservationIgnored var onExit: (() -> Void)?

    private(set) var status: Status = .starting
    private(set) var shellState: ShellState = .prompt
    private(set) var isAlternateScreen = false
    private(set) var title = ""
    /// The folder, environment, aliases: everything a shell process would hold.
    private(set) var context: ShellContext
    /// What the plugins' probes printed after the last command (see `ShellReport`).
    private(set) var shellValues: [String: String] = [:]
    private(set) var blocks: [CommandBlock] = []
    private(set) var running: CommandRecord?
    /// Rows the live block shows for the running command.
    private(set) var liveRows = 1
    var promptText = ""
    /// ⇧⌘E: the environment list is showing.
    var showingEnvironment = false

    var cwd: String { context.cwd }
    var usesNativePrompt: Bool { !isAlternateScreen }
    var displayMode: DisplayMode { usesNativePrompt ? .blocks : .terminal }
    var runningCommand: CommandRecord? { running }
    var lastFinished: CommandBlock? { blocks.last }

    /// The shell's state, as plugins see it.
    var shell: ShellSnapshot {
        var values = shellValues
        values["core.home"] = context.home
        values["core.path"] = context.environment["PATH"]
        return ShellSnapshot(cwd: context.cwd, home: context.home, isLocal: true,
                             lastExitCode: blocks.last?.exitCode, values: values)
    }

    @ObservationIgnored let terminalView: TerminalView
    @ObservationIgnored private(set) var engine: TerminalEngine?
    @ObservationIgnored private var process: ShellProcess?
    @ObservationIgnored private var grid: (columns: Int, rows: Int, cellWidth: Int, cellHeight: Int)?
    @ObservationIgnored weak var promptView: NSView?
    @ObservationIgnored private var appearanceObservation: NSKeyValueObservation?
    @ObservationIgnored private var probeRound = 0
    /// For a tab opened on another machine: where ssh connects as soon as the tab is ready.
    @ObservationIgnored private var sshDestination: String?
    @ObservationIgnored private var closesAfterInitialCommand = false
    /// Where zsh leaves its state after a line run there.
    @ObservationIgnored private let stateFolder = NSTemporaryDirectory() + "swiftty-\(UUID().uuidString)"

    /// Horizontal space around output: list padding + card padding.
    static let outputInset: CGFloat = 26

    init(cwd: String? = nil, ssh destination: String? = nil) {
        context = ShellContext(cwd: cwd ?? NSHomeDirectory(), environment: [:])
        sshDestination = destination
        closesAfterInitialCommand = destination != nil
        terminalView = TerminalView()
        terminalView.terminalDelegate = self
        terminalView.sizesGridToBounds = false
        terminalView.rowWindowProvider = { [weak self] frame in self?.liveWindow(for: frame) }
        engine = try? TerminalEngine()
        engine?.onTitleChanged = { [weak self] t in self?.title = t }
        engine?.onBell = { NSSound.beep() }
        // Programs ask the terminal things (cursor position, colors): answer them.
        engine?.onReply = { [weak self] data in self?.process?.write(data) }
        terminalView.engine = engine
        configureTerminalView()
        applyTheme()
        appearanceObservation = NSApp.observe(\.effectiveAppearance) { [weak self] _, _ in
            Task { @MainActor in self?.applyTheme() }
        }
        Task { [weak self] in
            let startup = await Zsh.startup.value
            self?.ready(startup)
        }
    }

    // MARK: Starting and stopping

    /// The user's environment is known: the tab can run commands.
    private func ready(_ startup: Zsh.Snapshot) {
        context.environment = startup.environment
        context.aliases = startup.aliases
        context.functions = startup.functions
        status = .live
        refreshProbes()
        runInitialCommand()
    }

    private func runInitialCommand() {
        guard status == .live, grid != nil, shellState == .prompt else { return }
        if let destination = sshDestination {
            sshDestination = nil
            // Started directly, not through the command line: the name is never read as syntax.
            spawn(ShellProcess.Launch(executable: "/usr/bin/ssh", arguments: ["--", destination],
                                      environment: context.environment, cwd: context.cwd),
                  record: CommandRecord(command: "ssh " + destination, startedAt: Date()))
            return
        }
        #if DEBUG
        DebugAutorun.next(for: self)
        #endif
    }

    /// The tab is closing: end what runs in it.
    func stop() {
        onExit = nil
        process?.terminate()
        try? FileManager.default.removeItem(atPath: stateFolder)
    }

    private func receive(_ data: Data) {
        guard let engine else { return }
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

    /// Send bytes to the running program.
    private func send(_ data: Data?) {
        if let data { process?.write(data) }
    }

    // MARK: Running commands

    /// Run the prompt's text. Returns false when it stays in the prompt (the line can't
    /// run as it is; the prompt says why).
    /// - Parameter inZsh: hand the whole line to zsh, whatever it is (⌘Return).
    @discardableResult
    func submit(_ text: String, inZsh: Bool = false) -> Bool {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard status == .live, shellState == .prompt, grid != nil else { return false }
        guard !line.isEmpty else { return true }
        let plan = inZsh ? NativeShell.Plan(action: .zsh(reason: "")) : NativeShell.plan(line, state: context)
        switch plan.action {
        case .empty:
            return true
        case .incomplete, .notFound:
            NSSound.beep()
            return false
        case .assign(let values):
            accept(line)
            context.environment.merge(values) { $1 }
            note(line, BlockNote(symbol: "equal.circle", text: "Set " + values.keys.sorted().joined(separator: ", ")))
        case .builtin(let name, let arguments):
            accept(line)
            runBuiltin(name, arguments, line: line)
        case .run(let path, let arguments, let environment):
            accept(line)
            var environment = environment
            environment["PWD"] = context.cwd
            spawn(ShellProcess.Launch(executable: path, arguments: arguments, environment: environment, cwd: context.cwd),
                  record: CommandRecord(command: line, startedAt: Date()))
        case .zsh:
            accept(line)
            Zsh.prepare(stateFolder: stateFolder)
            var environment = context.environment
            environment["PWD"] = context.cwd
            spawn(Zsh.launch(line, stateFolder: stateFolder, environment: environment, cwd: context.cwd),
                  record: CommandRecord(command: line, startedAt: Date(), viaZsh: true))
        }
        return true
    }

    private func accept(_ line: String) {
        CommandHistory.shared.add(line)
        promptText = ""
    }

    /// A block for something Swiftty did itself, with no program behind it.
    private func note(_ line: String, _ note: BlockNote) {
        context.lastExitCode = note.isError ? 1 : 0
        blocks.append(CommandBlock(id: UUID(), command: line, output: StyledText(),
                                   exitCode: note.isError ? 1 : 0, note: note))
        commandEnded()
    }

    private func runBuiltin(_ name: String, _ arguments: [String], line: String) {
        switch name {
        case "cd":
            let target = arguments.first ?? "~"
            if target == "-", context.previousCwd == nil {
                note(line, BlockNote(symbol: "folder.badge.questionmark", text: "No earlier folder to go back to", isError: true))
                return
            }
            let path = target == "-" ? context.previousCwd! : context.absolute(target)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
                note(line, BlockNote(symbol: "folder.badge.questionmark", text: "No folder at \(shell.abbreviated(path))", isError: true))
                return
            }
            guard FileManager.default.isExecutableFile(atPath: path) else {
                note(line, BlockNote(symbol: "lock", text: "No permission to open \(shell.abbreviated(path))", isError: true))
                return
            }
            if path != context.cwd {
                context.previousCwd = context.cwd
                context.cwd = path
            }
            note(line, BlockNote(symbol: "folder", text: shell.abbreviated(path)))
        case "export":
            var names: [String] = []
            for argument in arguments {
                guard let eq = argument.firstIndex(of: "=") else { continue }
                let key = String(argument[..<eq])
                guard NativeShell.isName(key) else {
                    note(line, BlockNote(symbol: "exclamationmark.triangle", text: "\(key) can't be a variable's name", isError: true))
                    return
                }
                context.environment[key] = String(argument[argument.index(after: eq)...])
                names.append(key)
            }
            if arguments.isEmpty {
                showingEnvironment = true
                note(line, BlockNote(symbol: "list.bullet.rectangle", text: "\(context.environment.count) variables"))
            } else {
                note(line, BlockNote(symbol: "equal.circle", text: names.isEmpty ? "Nothing to set" : "Set " + names.joined(separator: ", ")))
            }
        case "unset":
            let known = arguments.filter { context.environment[$0] != nil }
            for key in known { context.environment[key] = nil }
            note(line, BlockNote(symbol: "minus.circle", text: known.isEmpty ? "Nothing to remove" : "Removed " + known.joined(separator: ", ")))
        case "clear":
            clearScreen()
            commandEnded()
        case "exit":
            let onExit = onExit
            self.onExit = nil
            onExit?()
        default:
            break
        }
    }

    /// Start a program for the command line `record`, on a new pseudo-terminal.
    private func spawn(_ launch: ShellProcess.Launch, record: CommandRecord) {
        guard let engine, let grid else { return }
        terminalView.scrollToBottom()
        // Mark where this command's output starts, the way a shell's integration would.
        engine.write(Data("\u{1b}]133;A\u{07}\u{1b}]133;B\u{07}\r\n\u{1b}]133;C\u{07}".utf8))
        do {
            process = try ShellProcess(
                launch, columns: grid.columns, rows: grid.rows, cellWidth: grid.cellWidth, cellHeight: grid.cellHeight,
                onOutput: { [weak self] in self?.receive($0) },
                onExit: { [weak self] in self?.finished(record, code: $0) })
            running = record
            liveRows = 1
            shellState = .running
        } catch {
            engine.write(Data("\u{1b}]133;D;126\u{07}".utf8))
            note(record.command, BlockNote(symbol: "exclamationmark.triangle", text: String(describing: error), isError: true))
        }
        configureTerminalView()
        updateFocus()
    }

    /// The program ended: its output becomes a block.
    private func finished(_ record: CommandRecord, code: Int32) {
        process = nil
        if let engine {
            // Undo what the program may have left switched on (full screen, mouse, hidden cursor).
            // (Leaving the full screen also moves the cursor back, so only when it is on.)
            if engine.isAlternateScreen { engine.write(Data("\u{1b}[?1049l".utf8)) }
            engine.write(Data("\u{1b}[?1l\u{1b}[?25h\u{1b}[?2004l\u{1b}[?1004l\u{1b}[?1000l\u{1b}[?1002l\u{1b}[?1003l\u{1b}[?1006l\u{1b}>\u{1b}[0m".utf8))
            engine.write(Data("\u{1b}]133;D;\(code)\u{07}".utf8))
        }
        let output = engine?.captureFinishedOutput() ?? StyledText()
        // Start the next command on a line of its own, whether or not this one ended its last line.
        engine?.write(Data((String(repeating: " ", count: max((grid?.columns ?? 80) - 1, 1)) + "\r\u{1b}[K").utf8))
        noteScreen()

        if record.viaZsh, let snapshot = Zsh.read(stateFolder: stateFolder) { adopt(snapshot) }
        context.lastExitCode = code
        blocks.append(CommandBlock(id: record.id, command: record.command, output: output, exitCode: code,
                                   duration: Date().timeIntervalSince(record.startedAt), viaZsh: record.viaZsh))
        running = nil
        shellState = .prompt
        configureTerminalView()
        terminalView.refresh()
        updateFocus()
        if closesAfterInitialCommand {
            closesAfterInitialCommand = false
            // A tab opened for one command (ssh to a machine) goes with it, unless it failed.
            if code == 0, let onExit {
                self.onExit = nil
                onExit()
                return
            }
        }
        commandEnded()
    }

    /// Take over what a line run in zsh changed: its folder, variables, aliases and functions.
    private func adopt(_ snapshot: Zsh.Snapshot) {
        context.environment = snapshot.environment
        context.aliases = snapshot.aliases
        context.functions = snapshot.functions
        if let cwd = snapshot.cwd, cwd != context.cwd, FileManager.default.fileExists(atPath: cwd) {
            context.previousCwd = context.cwd
            context.cwd = cwd
        }
    }

    private func commandEnded() {
        closesAfterInitialCommand = false
        refreshProbes()
        #if DEBUG
        DebugAutorun.next(for: self)
        #endif
    }

    /// Ask the plugins' probes about the folder and environment as they are now.
    private func refreshProbes() {
        probeRound += 1
        let round = probeRound
        let probes = PluginRegistry.shared.probes
        let cwd = context.cwd
        var environment = context.environment
        environment["PWD"] = cwd
        Task { [weak self] in
            let values = await ShellReport.run(probes: probes, cwd: cwd, environment: environment)
            guard let self, round == self.probeRound, values != self.shellValues else { return }
            self.shellValues = values
        }
    }

    /// Set a variable from outside the command line (the environment list).
    func setVariable(_ name: String, to value: String?) {
        context.environment[name] = value
        refreshProbes()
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

    /// Viewport rows of the running command's output.
    private func liveWindow(for frame: TerminalFrame) -> Range<Int>? {
        guard displayMode == .blocks else { return nil }
        let cursorIndex = frame.cursor.y - frame.firstRow
        guard cursorIndex >= 0, cursorIndex < frame.rowSemantic.count else { return nil }
        // Output starts after the last prompt/command-line row above the cursor.
        var startIndex = frame.firstRow < 0 ? -frame.firstRow : 0
        var i = cursorIndex
        while i >= 0 {
            if frame.rowSemantic[i] != 0 { startIndex = i + 1; break }
            i -= 1
        }
        let start = startIndex + frame.firstRow
        var end = frame.cursor.y
        // Leave out a blank cursor row at the end, unless it's all there is.
        if end > start, frame.cells[cursorIndex].allSatisfy(\.isBlank) { end -= 1 }
        let count = max(1, end - start + 1)
        if count != liveRows {
            DispatchQueue.main.async { [weak self] in self?.liveRows = count }
        }
        return start..<(start + count)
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
        if usesNativePrompt && shellState == .prompt, let promptView, let window = promptView.window {
            window.makeFirstResponder(promptView)
        } else if let window = terminalView.window {
            window.makeFirstResponder(terminalView)
        }
    }

    // MARK: Commands

    /// Run a finished block's command again, the way it ran before.
    func rerun(_ block: CommandBlock) {
        submit(block.command, inZsh: block.viaZsh)
    }

    /// ⌃C and friends typed in the prompt while nothing runs there: nothing to send.
    func sendControl(_ letter: Character) {
        guard let ascii = letter.asciiValue else { return }
        send(Data([ascii & 0x1F]))
    }

    /// ⌘K: remove the blocks and clear the terminal.
    func clearScreen() {
        blocks.removeAll()
        // A running program keeps its screen; otherwise clear our own copy, scrollback included.
        guard shellState == .prompt, !isAlternateScreen else { return }
        engine?.write(Data("\u{1b}[H\u{1b}[2J\u{1b}[3J".utf8))
        terminalView.refresh()
    }

    private func applyTheme() {
        let dark = NSApp.effectiveAppearance.isDark
        engine?.setDefaultColors(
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
        send(data)
    }

    func terminalView(_ view: TerminalView, paste text: String) {
        send(engine?.encode(paste: text))
    }

    func terminalView(_ view: TerminalView, didResizeTo columns: Int, rows: Int, cellWidth: Int, cellHeight: Int) {
        grid = (columns, rows, cellWidth, cellHeight)
        engine?.resize(columns: columns, rows: rows, cellWidth: cellWidth, cellHeight: cellHeight)
        process?.resize(columns: columns, rows: rows, cellWidth: cellWidth, cellHeight: cellHeight)
        runInitialCommand()
        terminalView.refresh()
    }

    func terminalViewFocusChanged(_ view: TerminalView, focused: Bool) {
        send(engine?.encode(focused: focused))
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
    static var submittedAtBlockCount = -1

    static func next(for pane: PaneModel) {
        guard var q = queue, !q.isEmpty else { return }
        if owner == nil { owner = pane }
        guard owner === pane else { return }
        // One command at a time: wait until the previous one has finished.
        guard pane.blocks.count > submittedAtBlockCount else { return }
        submittedAtBlockCount = pane.blocks.count
        pane.terminalView.window?.makeKeyAndOrderFront(nil)
        let cmd = q.removeFirst()
        queue = q
        Task {
            try? await Task.sleep(for: .milliseconds(400))
            // "zsh!line" runs the line in zsh, as ⌘Return does.
            if cmd.hasPrefix("zsh!") {
                pane.submit(String(cmd.dropFirst(4)), inZsh: true)
            } else if !pane.submit(cmd) {
                // Refused (no such program): leave it in the prompt, as typing it would.
                pane.promptText = cmd
                submittedAtBlockCount = -1
                next(for: pane)
            }
        }
    }
}
#endif
