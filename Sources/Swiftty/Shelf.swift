import AppKit
import Observation
import SwiftUI
import TerminalKit

/// A command that runs minimised: off the block list, as a chip on the shelf above the
/// prompt, while the pane it was started in runs other commands.
///
/// It is the program it was, on the terminal it had: the pane hands over the terminal
/// engine, and the backend gives the program a tab of its own on the same connection (see
/// `BackendConnection.detachProgram`), so what it prints and what is typed for it no
/// longer go through the pane. A click on its chip shows the terminal.
@MainActor
@Observable
final class ShelfJob: Identifiable {
    let id: UUID
    let command: String
    let startedAt: Date
    /// How the program ended; nil while it runs.
    private(set) var exitCode: Int32?
    private(set) var endedAt: Date?
    /// What the chip is called, when it was given a name of its own.
    var customName: String?
    /// What the chip says: its own name, or the command.
    var name: String { customName ?? command }
    /// The chip's name is being changed.
    var isRenaming = false
    /// Why the program is no longer heard of, when it didn't end by itself.
    private(set) var problem: String?

    var isRunning: Bool { exitCode == nil }
    var failed: Bool { exitCode.map { $0 != 0 } ?? false }

    @ObservationIgnored let engine: TerminalEngine
    /// What a click on a link in the program's output does (the pane's to decide).
    @ObservationIgnored var onLinkClick: ((URL) -> Void)?
    /// The program's own tab on the backend; nil once it has been closed.
    @ObservationIgnored private var connection: BackendConnection?
    /// Shows the program's terminal. Made when the chip is first opened: a job nobody
    /// looks at has no view.
    @ObservationIgnored private var view: TerminalView?

    init(_ record: CommandRecord, engine: TerminalEngine) {
        id = record.id
        command = record.command
        startedAt = record.startedAt
        self.engine = engine
    }

    /// The pane has handed the program over: its terminal answers to the job from here on.
    func adopt(_ connection: BackendConnection) {
        self.connection = connection
        engine.onTitleChanged = nil
        engine.onBell = { NSSound.beep() }
        engine.onReply = { [weak self] data in self?.connection?.type(data) }
    }

    /// What the backend says in the program's own tab.
    func heard(_ event: BackendConnection.Event) {
        switch event {
        case .output(let data):
            engine.write(data)
            view?.refresh()
        case .message(let message):
            guard message.ev == "exit", isRunning else { return }
            exitCode = message.code ?? -1
            endedAt = Date()
            // The cursor was the program's.
            view?.showsCursor = false
            hangUp()
        case .closed(let said):
            guard isRunning else { return }
            // The backend went, and the program with it.
            connection = nil
            exitCode = -1
            endedAt = Date()
            problem = said.isEmpty ? "The connection ended while this was running." : said
        }
    }

    /// Stop or kill the program from outside it.
    func stop(_ how: PaneModel.Stop) {
        guard isRunning else { return }
        connection?.send(BackendRequest(op: "signal", signal: how.rawValue))
    }

    /// The job is off the shelf (or its tab is closing): a program that still runs is hung up on.
    func hangUp() {
        connection?.close()
        connection = nil
    }

    /// Give the chip another name; none (or nothing but blanks) is the command again.
    func rename(to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        customName = name.isEmpty || name == command ? nil : name
    }

    /// Take the program to a pane's own tab on the backend, where nothing may be running
    /// (see `BackendConnection.moveProgram`). False is heard when it didn't go.
    func moveProgram(to pane: BackendConnection, moved: @escaping @MainActor (Bool) -> Void) {
        guard isRunning, let connection else { moved(false); return }
        connection.moveProgram(to: pane, moved: moved)
    }

    /// The program is a pane's again, and its terminal with it: the job has nothing left.
    func release() {
        view?.engine = nil
        hangUp()
    }

    /// The view that shows the program's terminal, for whoever shows the job.
    var terminalView: TerminalView {
        if let view { return view }
        let made = TerminalView()
        made.terminalDelegate = self
        made.backgroundOverride = .clear
        made.showsCursor = isRunning
        made.onAppearanceChange = { [weak self, weak made] in
            guard let self, let made else { return }
            self.engine.useTheme(dark: made.effectiveAppearance.isDark)
            made.refresh()
        }
        made.onLinkClick = { [weak self] in self?.onLinkClick?($0) }
        made.engine = engine
        view = made
        return made
    }

    /// The room a terminal of the usual size takes in the view.
    var terminalSize: CGSize {
        let view = terminalView, cell = view.cellSize, insets = view.contentInsets
        let grid = PaneModel.Grid.standard
        // (A point over, so that rounding to whole pixels never costs the last column or row.)
        return CGSize(width: CGFloat(grid.columns) * cell.width + insets.left + insets.right + 1,
                      height: CGFloat(grid.rows) * cell.height + insets.top + insets.bottom + 1)
    }
}

extension ShelfJob: TerminalViewDelegate {
    func terminalView(_ view: TerminalView, send data: Data) {
        if isRunning { connection?.type(data) }
    }

    func terminalView(_ view: TerminalView, paste text: String) {
        if isRunning { connection?.type(engine.encode(paste: text)) }
    }

    func terminalView(_ view: TerminalView, didResizeTo columns: Int, rows: Int, cellWidth: Int, cellHeight: Int) {
        // The program's terminal is as large as what shows it.
        engine.resize(columns: columns, rows: rows, cellWidth: cellWidth, cellHeight: cellHeight)
        if isRunning {
            connection?.send(BackendRequest(op: "resize", cols: columns, rows: rows,
                                            xpx: columns * cellWidth, ypx: rows * cellHeight))
        }
        view.refresh()
    }

    func terminalViewFocusChanged(_ view: TerminalView, focused: Bool) {
        if isRunning, let data = engine.encode(focused: focused) { connection?.type(data) }
    }
}

// MARK: - Views

/// The shelf: one chip per minimised command and per forwarded port, above the prompt bar.
struct Shelf: View {
    let pane: PaneModel

    var body: some View {
        HStack(spacing: 6) {
            ForEach(pane.jobs) { job in
                JobChip(pane: pane, job: job)
                    .transition(.scale(scale: 0.9).combined(with: .opacity))
            }
            ForEach(pane.forwards) { forward in
                ForwardChip(pane: pane, forward: forward)
                    .transition(.scale(scale: 0.9).combined(with: .opacity))
            }
            Spacer(minLength: 0)
        }
        .animation(.snappy, value: pane.jobs.map(\.id) + pane.forwards.map(\.id))
    }
}

/// One minimised command: whether it runs, what it is, and the last thing it said. A click
/// opens its terminal.
struct JobChip: View {
    let pane: PaneModel
    let job: ShelfJob
    @State private var showing = false

    var body: some View {
        Button { showing = true } label: {
            HStack(spacing: 6) {
                status
                Text(verbatim: job.name)
                    .font(.system(size: 11, weight: .semibold, design: job.customName == nil ? .monospaced : .default))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 220)
            }
            // As wide as what it says, up to the most it may take.
            .fixedSize()
            .padding(.horizontal, 10).padding(.vertical, 5)
            // Out of the bar, a chip is a piece of glass of its own.
            .glassEffect(.regular.interactive(), in: .capsule)
            .overlay {
                if job.failed { Capsule().strokeBorder(Color.red.opacity(0.55), lineWidth: 1) }
            }
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .help(job.customName == nil ? (job.isRunning ? "Runs minimised. Click to see it and type into it." : "Ended. Click to see what it printed.") : job.command)
        // The name is changed in a popover of its own: a window with its own keyboard,
        // so the pane's prompt and the chip's field never share one.
        .background {
            Color.clear.popover(isPresented: Bindable(job).isRenaming, arrowEdge: .top) {
                JobNameField(job: job)
            }
        }
        .contextMenu { MenuEntries(entries: pane.menu(for: job)) }
        .popover(isPresented: $showing, arrowEdge: .top) {
            JobTerminal(pane: pane, job: job)
        }
    }

    @ViewBuilder private var status: some View {
        if let code = job.exitCode {
            Image(systemName: code == 0 ? "checkmark.circle.fill" : "xmark.circle.fill")
                .font(.system(size: 10.5))
                .foregroundStyle(code == 0 ? .green : .red)
        } else {
            Circle().fill(.green).frame(width: 7, height: 7)
        }
    }
}

/// A minimised command's terminal, opened from its chip: the program takes typing here as
/// it did in the pane.
struct JobTerminal: View {
    let pane: PaneModel
    let job: ShelfJob
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    if job.customName != nil {
                        Text(verbatim: job.name)
                            .font(.system(size: 13, weight: .semibold))
                            .lineLimit(1)
                    }
                    Text(verbatim: job.command)
                        .font(.system(size: job.customName == nil ? 13 : 11, weight: job.customName == nil ? .semibold : .regular, design: .monospaced))
                        .foregroundStyle(job.customName == nil ? .primary : .secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 12)
                if job.isRunning {
                    Button {
                        dismiss()
                        pane.restore(job)
                    } label: { Label("Restore", systemImage: "arrow.up.left.and.arrow.down.right") }
                        .disabled(!pane.canRestore(job))
                        .help("Bring the program back into the pane, as the running command")
                    Button { job.stop(.terminate) } label: { Label("Stop", systemImage: "stop.fill") }
                        .help("Ask the program to end")
                    Button { job.stop(.kill) } label: {
                        Label { Text("Kill") } icon: { Image(systemName: "xmark.octagon.fill").foregroundStyle(.red) }
                    }
                    .help("End the program at once, without letting it clean up")
                } else {
                    BlockBadge(exitCode: job.exitCode, duration: job.endedAt?.timeIntervalSince(job.startedAt))
                    Button {
                        dismiss()
                        pane.remove(job)
                    } label: { Label("Remove", systemImage: "xmark") }
                }
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .labelStyle(.titleAndIcon)
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 4)
            if let problem = job.problem {
                Label(problem, systemImage: "bolt.horizontal")
                    .font(.system(size: 12))
                    .foregroundStyle(.red)
                    .padding(.horizontal, 14)
            }
            JobTerminalHost(job: job)
                .frame(width: job.terminalSize.width, height: job.terminalSize.height)
        }
    }
}

/// Where a chip's name is typed: Return keeps it, Escape leaves it as it was. An empty
/// name makes the chip say its command again.
private struct JobNameField: View {
    let job: ShelfJob
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        TextField(job.command, text: $text)
            .textFieldStyle(.roundedBorder)
            .frame(width: 220)
            .focused($focused)
            .onSubmit {
                job.rename(to: text)
                job.isRenaming = false
            }
            .onExitCommand { job.isRenaming = false }
            .padding(12)
            .onAppear {
                text = job.customName ?? ""
                focused = true
            }
    }
}

/// Holds a job's terminal view while its chip is open, and gives it the keyboard: in the
/// popover there is nothing else to type into.
private struct JobTerminalHost: NSViewRepresentable {
    let job: ShelfJob

    final class Container: NSView {
        func hold(_ terminal: TerminalView) {
            guard terminal.superview !== self else { return }
            terminal.frame = bounds
            terminal.autoresizingMask = [.width, .height]
            addSubview(terminal)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            subviews.first?.takeKeyboard()
        }
    }

    func makeNSView(context: Context) -> Container {
        let container = Container()
        container.hold(job.terminalView)
        return container
    }

    func updateNSView(_ container: Container, context: Context) {}
}

extension PaneModel {
    /// What a right click on a minimised command's chip offers.
    func menu(for job: ShelfJob) -> [MenuEntry] {
        [
            .item("Restore", symbol: "arrow.up.left.and.arrow.down.right", isEnabled: canRestore(job)) { [weak self] in self?.restore(job) },
            .item("Rename…", symbol: "pencil") { job.isRenaming = true },
            .item("Copy Command", symbol: "terminal") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(job.command, forType: .string)
            },
            .divider,
            .item("Stop", symbol: "stop.fill", isEnabled: job.isRunning) { job.stop(.terminate) },
            .item("Kill", symbol: "xmark.octagon", isEnabled: job.isRunning) { job.stop(.kill) },
            .divider,
            .item(job.isRunning ? "End and Remove" : "Remove", symbol: "xmark") { [weak self] in self?.remove(job) },
        ]
    }
}
