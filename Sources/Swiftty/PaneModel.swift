import AppKit
import Observation
import TerminalKit

/// The command that is running now, from shell integration marks.
struct CommandRecord: Identifiable, Hashable {
    let id = UUID()
    var command: String
    var startedAt: Date
}

/// A finished command: its own native view in the block list.
struct CommandBlock: Identifiable, Hashable {
    let id: UUID
    var command: String
    var output: StyledText
    var exitCode: Int32?
    var duration: TimeInterval?

    var failed: Bool { (exitCode ?? 0) != 0 }
}

/// One terminal: a shell on its own pseudo-terminal, the engine that reads its output,
/// and the command blocks built from it.
@MainActor
@Observable
final class PaneModel {
    enum Status: Equatable {
        case starting
        case live
        case exited(Int)
        case failed(String)
    }

    enum ShellState: Equatable {
        case unknown   // no shell integration seen: classic terminal
        case prompt    // shell waits for a command: native prompt active
        case running   // a command runs: keys go to the terminal
    }

    /// How the pane is drawn.
    enum DisplayMode: Equatable {
        case blocks    // native block list + live block for the running command
        case terminal  // the whole grid: full-screen programs, or shells without integration
    }

    /// The machine the shell runs on.
    let host: HostModel
    /// Called once when the shell ends, after `status` says how.
    @ObservationIgnored var onExit: (() -> Void)?

    private(set) var status: Status = .starting
    private(set) var shellState: ShellState = .unknown
    private(set) var isAlternateScreen = false
    private(set) var title = ""
    private(set) var cwd = ""
    /// What the shell's probes reported before its current prompt (see `ShellReport`).
    private(set) var shellValues: [String: String] = [:]
    private(set) var preamble = StyledText()
    private(set) var blocks: [CommandBlock] = []
    private(set) var running: CommandRecord?
    /// Rows the live block shows for the running command.
    private(set) var liveRows = 1
    var promptText = ""

    var usesNativePrompt: Bool { shellState != .unknown && !isAlternateScreen }
    var displayMode: DisplayMode { usesNativePrompt ? .blocks : .terminal }
    var runningCommand: CommandRecord? { running }
    var lastFinished: CommandBlock? { blocks.last }

    /// The shell's state, as plugins see it.
    var shell: ShellSnapshot {
        ShellSnapshot(cwd: cwd, home: shellValues["core.home"] ?? host.home, isLocal: host.isLocal,
                      lastExitCode: blocks.last?.exitCode, values: shellValues)
    }

    /// True when the shell got as far as its first prompt.
    var reachedPrompt: Bool { shellState != .unknown }

    @ObservationIgnored let terminalView: TerminalView
    @ObservationIgnored private(set) var engine: TerminalEngine?
    @ObservationIgnored private var process: ShellProcess?
    @ObservationIgnored private let startDirectory: String?
    @ObservationIgnored private var grid: (columns: Int, rows: Int, cellWidth: Int, cellHeight: Int)?
    @ObservationIgnored weak var promptView: NSView?
    @ObservationIgnored private var appearanceObservation: NSKeyValueObservation?
    @ObservationIgnored private var reports = ShellReportScanner()

    /// Horizontal space around output: list padding + card padding.
    static let outputInset: CGFloat = 26

    init(host: HostModel, cwd: String? = nil) {
        self.host = host
        startDirectory = cwd
        terminalView = TerminalView()
        terminalView.terminalDelegate = self
        terminalView.sizesGridToBounds = false
        terminalView.rowWindowProvider = { [weak self] frame in self?.liveWindow(for: frame) }
        engine = try? TerminalEngine()
        engine?.onSemanticPrompt = { [weak self] event in self?.semantic(event) }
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
    }

    // MARK: The shell

    /// Start the shell, once the pane knows its size (so the shell never sees a wrong one).
    func start() {
        guard process == nil, status == .starting, let grid else { return }
        do {
            process = try ShellProcess(
                host.launch(cwd: startDirectory), columns: grid.columns, rows: grid.rows,
                cellWidth: grid.cellWidth, cellHeight: grid.cellHeight,
                onOutput: { [weak self] in self?.receive($0) },
                onExit: { [weak self] in self?.exited($0) })
            status = .live
        } catch {
            status = .failed(String(describing: error))
        }
    }

    /// End the shell (closing its tab).
    func stop() {
        onExit = nil
        process?.terminate()
    }

    private func receive(_ data: Data) {
        guard let engine else { return }
        // Take the shell's state reports out first, so the state is current
        // by the time the prompt mark that follows them is handled.
        let scanned = reports.feed(data)
        if let latest = scanned.reports.last { apply(report: latest) }
        engine.write(scanned.passthrough)
        let alt = engine.isAlternateScreen
        if alt != isAlternateScreen {
            isAlternateScreen = alt
            configureTerminalView()
            updateFocus()
        }
        terminalView.refresh()
    }

    private func exited(_ code: Int32) {
        process = nil
        running = nil
        status = .exited(Int(code))
        terminalView.refresh()
        onExit?()
        onExit = nil
    }

    /// Send bytes to the shell.
    private func send(_ data: Data?) {
        if let data { process?.write(data) }
    }

    // MARK: Shell integration

    private func semantic(_ event: SemanticPromptEvent) {
        let wasUnknown = shellState == .unknown
        switch event {
        case .promptStart:
            shellState = .prompt
            running = nil
            updateCwd()
            #if DEBUG
            DebugAutorun.next(for: self)
            #endif
        case .inputStart:
            if shellState == .unknown { shellState = .prompt }
        case .outputStart(let command):
            running = CommandRecord(command: command, startedAt: Date())
            liveRows = 1
            shellState = .running
        case .commandEnd(let code):
            // The terminal holds the finished output right now: capture it as text.
            let output = engine?.captureFinishedOutput() ?? StyledText()
            let record = running
            let command = record?.command ?? ""
            if command == "clear" || command.hasPrefix("clear ") || command == "reset" {
                preamble = StyledText()
                blocks.removeAll()
            } else {
                blocks.append(CommandBlock(
                    id: record?.id ?? UUID(), command: command, output: output, exitCode: code,
                    duration: record.map { Date().timeIntervalSince($0.startedAt) }))
            }
            running = nil
        }
        if wasUnknown && shellState != .unknown { configureTerminalView() }
        updateFocus()
    }

    private func updateCwd() {
        guard let engine else { return }
        let raw = engine.pwd
        let path = URL(string: raw)?.path(percentEncoded: false) ?? raw
        if !path.isEmpty, path != cwd { cwd = path }
    }

    private func apply(report values: [String: String]) {
        if values != shellValues { shellValues = values }
        host.noteHome(values["core.home"])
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

    /// Run the prompt's text in the shell.
    func submit(_ text: String) {
        let command = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty, let engine, process != nil else { return }
        CommandHistory.shared.add(command)
        promptText = ""
        terminalView.scrollToBottom()
        // The shell's line editor takes it as a paste, then Return runs it.
        send(engine.encode(paste: command))
        send(engine.encode(key: .enter) ?? Data([0x0D]))
    }

    /// Run a finished block's command again.
    func rerun(_ block: CommandBlock) {
        guard shellState == .prompt else { return }
        submit(block.command)
    }

    /// Send a control character to the shell (e.g. ⌃C from the prompt).
    func sendControl(_ letter: Character) {
        guard let ascii = letter.asciiValue else { return }
        send(Data([ascii & 0x1F]))
    }

    /// ⌘K: remove the blocks and clear the terminal.
    func clearScreen() {
        preamble = StyledText()
        blocks.removeAll()
        guard !isAlternateScreen else { return }
        // Clear our own copy (screen and scrollback); at a prompt, have the shell draw it again.
        engine?.write(Data("\u{1b}[H\u{1b}[2J\u{1b}[3J".utf8))
        if shellState == .prompt { send(Data([0x0C])) }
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
        if let process {
            process.resize(columns: columns, rows: rows, cellWidth: cellWidth, cellHeight: cellHeight)
        } else {
            start()
        }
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
/// submit path in the first pane that reaches a Swiftty prompt.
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
            pane.submit(cmd)
        }
    }
}
#endif
