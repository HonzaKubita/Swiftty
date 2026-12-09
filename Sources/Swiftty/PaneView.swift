import AppKit
import SwiftUI
import TerminalKit

extension EnvironmentValues {
    /// Where the keyboard belongs in the pane a view is part of. Nowhere (`.none`) outside a
    /// pane, in a pane that isn't its window's selected tab, and while something of the
    /// window's own has it (the host picker, a tab's name being edited).
    @Entry var keyboardTarget: PaneModel.FocusTarget = .none
    /// The pane a view is part of is the one its window's commands act on (the selected
    /// tab's pane with the keyboard): Return and Escape are its buttons', not those of
    /// another pane's.
    @Entry var isCommandPane = false
}

extension WindowState {
    /// Where the keyboard belongs for one of the window's panes: where the pane says, while
    /// it is the selected tab's and nothing of the window's own has the keyboard.
    func focusTarget(of pane: PaneModel) -> PaneModel.FocusTarget {
        guard selectedTab?.pane === pane, !pickingHost, !editingTabName else { return .none }
        return pane.focusTarget
    }
}

extension NSView {
    /// Take the keyboard. The views of a pane that can hold it (the prompt, the terminal,
    /// what is open over the pane) each know from `keyboardTarget` whether it is theirs, and
    /// take it at two moments: when it becomes theirs while they are in the window, and when
    /// they come into the window while it is theirs. Nothing hands it to them, and nothing
    /// else decides: what else in the window may have the keys (a tab's name being edited)
    /// is part of `keyboardTarget`, so a view whose turn it is takes them.
    func takeKeyboard() {
        window?.makeFirstResponder(self)
    }
}

/// Shows the pane's terminal. The terminal view is the pane's own (one for the tab, whatever
/// runs in it); whichever host is on screen holds it, and gives it the keyboard when the
/// keyboard is the running program's.
struct TerminalHost: NSViewRepresentable {
    let pane: PaneModel
    /// The rows to be as tall as (the live block shows what the program has written so
    /// far); nil to take the room that is offered (a full-screen program).
    var rows: Int?
    @Environment(\.keyboardTarget) private var keyboardTarget
    @Environment(\.paneMenu) private var paneMenu

    final class Container: NSView {
        var isKeyboardTarget = false { didSet { if isKeyboardTarget, !oldValue { giveKeyboard() } } }
        /// The pane's right-click menu (the terminal has none of its own, and passes the click on).
        var paneMenu: (@MainActor () -> [MenuEntry])?
        /// What a right click on a link in the terminal offers, before the pane's menu.
        var linkMenu: (@MainActor (URL) -> [MenuEntry])?

        override func menu(for event: NSEvent) -> NSMenu? {
            var entries: [MenuEntry] = []
            if let terminal = subviews.first as? TerminalView, let link = terminal.link(at: terminal.convert(event.locationInWindow, from: nil)) {
                entries = linkMenu?(link) ?? []
            }
            let panes = paneMenu?() ?? []
            if !entries.isEmpty, !panes.isEmpty { entries.append(.divider) }
            entries += panes
            guard !entries.isEmpty else { return super.menu(for: event) }
            let menu = NSMenu()
            menu.add(entries)
            return menu
        }

        /// Hold the terminal view (taking it from the host that showed it before).
        func hold(_ terminal: TerminalView) {
            guard terminal.superview !== self else { return }
            terminal.frame = bounds
            terminal.autoresizingMask = [.width, .height]
            addSubview(terminal)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if isKeyboardTarget { giveKeyboard() }
        }

        private func giveKeyboard() {
            subviews.first?.takeKeyboard()
        }
    }

    func makeNSView(context: Context) -> Container {
        let container = Container()
        container.hold(pane.terminalView)
        return container
    }

    func updateNSView(_ container: Container, context: Context) {
        container.isKeyboardTarget = keyboardTarget == .terminal
        container.paneMenu = paneMenu
        container.linkMenu = pane.linkActions(ownsOpenAndCopy: false).menu
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView container: Container, context: Context) -> CGSize? {
        guard let rows, let width = proposal.width, width.isFinite else { return nil }
        return CGSize(width: width, height: CGFloat(rows) * pane.terminalView.cellSize.height)
    }
}

/// One terminal pane: native command blocks (or the full terminal), with the prompt below.
///
/// The prompt bar is the pane's bottom safe-area inset: SwiftUI then keeps the list's content
/// and its scroll bar clear of the bar by itself, and nothing here measures the bar.
struct PaneView: View {
    let pane: PaneModel
    /// The window (or the Quick Terminal) the pane is shown in.
    let window: WindowState

    var body: some View {
        ZStack {
            // A file that is open (`view`, `edit`, the file browser) has the pane until it
            // is closed: beside another pane it can be read while that one is worked in.
            if let session = pane.session {
                DocumentViewer(session: session)
                    .id(session.id)
                    .transition(.opacity)
            } else {
                terminal
                    .transition(.opacity)
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .animation(.snappy(duration: 0.18), value: pane.session?.id)
        // Each view that can hold the keyboard reads this, and takes it when it is its own.
        .environment(\.keyboardTarget, window.focusTarget(of: pane))
        .environment(\.isCommandPane, window.selectedTab?.pane === pane)
        .environment(\.paneMenu, { [weak window, weak pane] in
            if let window, let pane { window.menu(for: pane) } else { [] }
        })
    }

    /// The pane as a terminal: the blocks or the running program, the prompt, and what
    /// opens over them.
    private var terminal: some View {
        Group {
            switch pane.displayMode {
            case .blocks:
                BlockList(pane: pane)
            case .terminal:
                TerminalHost(pane: pane)
            }
        }
        // What is left for the list or the terminal, above the bar: the grid is sized from it.
        .onGeometryChange(for: CGSize.self) { $0.size } action: { pane.layout(viewport: $0) }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            // (The room between the newest block and the bar is the bar's own, so there is
            // none when a full-screen program has the pane and there is no bar.)
            if pane.status != .live && pane.status != .starting {
                ConnectionBar(pane: pane)
                    .padding(.top, BlockList.spacing)
            } else if pane.usesNativePrompt {
                PromptBar(pane: pane, controller: pane.prompt)
                    .padding(.top, BlockList.spacing)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .alert("Reach \(pane.linkQuestion?.target ?? "") on \(pane.machineName) from this Mac?",
               isPresented: Binding { pane.linkQuestion != nil } set: { if !$0 { pane.linkQuestion = nil } },
               presenting: pane.linkQuestion) { question in
            Button("Forward and Open") { pane.openForwarded(question.url) }
                .keyboardShortcut(.defaultAction)
            Button("Open As It Is") { NSWorkspace.shared.open(question.url) }
            Button("Cancel", role: .cancel) {}
        } message: { question in
            Text("The link names \(pane.machineName) itself, so this Mac's browser would look for it here. Swiftty can forward the port: \(question.target) there is then reachable on this Mac, for as long as its chip is above the prompt.")
        }
        .environmentList(pane)
        .outputViewer(pane)
        .fileBrowser(pane)
        .animation(.spring(duration: 0.35, bounce: 0.15), value: pane.usesNativePrompt)
        // A right click anywhere in the pane that isn't something's own (a block has more to offer).
        .contextMenu { MenuEntries(entries: window.menu(for: pane)) }
    }
}

/// Finished commands as native cards in a native scroll view, then the running command.
struct BlockList: View {
    let pane: PaneModel

    /// Space between blocks, and between the newest block and the prompt.
    static let spacing: CGFloat = 10

    @State private var position = ScrollPosition(edge: .bottom)
    /// The list is at its end, and stays there as it grows. Scrolling away from the end
    /// lets go of it; scrolling back to the end, or running a command, takes hold again.
    @State private var follows = true

    /// Where the list is, as far as following goes.
    private struct Extent: Equatable {
        /// How far the end of the list is below what is shown.
        var toEnd: CGFloat
        var content: CGFloat
        var room: CGFloat

        /// Near enough to the end to count as being there.
        static let slack: CGFloat = 24
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Self.spacing) {
                ForEach(pane.blocks) { block in
                    BlockCard(pane: pane, block: block)
                        .transition(.asymmetric(insertion: .opacity.combined(with: .offset(y: 8)), removal: .opacity))
                }
                if let running = pane.running {
                    LiveBlockCard(pane: pane, record: running)
                        .transition(.opacity)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 12)
            .animation(.snappy(duration: 0.25), value: pane.blocks.map(\.id))
        }
        // No scroll bar. With a mouse plugged in (or "Show scroll bars: Always") the system's
        // bar takes a lane of its own the moment the list overflows, and every block gets
        // narrower then; SwiftUI has no setting for a bar that floats over the content.
        .scrollIndicators(.never)
        .defaultScrollAnchor(.bottom)
        .scrollPosition($position)
        .onScrollGeometryChange(for: Extent.self) { geometry in
            Extent(toEnd: geometry.contentSize.height + geometry.contentInsets.bottom - geometry.contentOffset.y - geometry.containerSize.height,
                   content: geometry.contentSize.height, room: geometry.containerSize.height)
        } action: { old, new in
            if new.content != old.content || new.room != old.room {
                // The list grew (a block, more output) or its room changed: it stays at its end, if it was there.
                if follows, new.toEnd > 1 { position.scrollTo(edge: .bottom) }
            } else {
                // It was scrolled: away from the end, or back to it.
                follows = new.toEnd < Extent.slack
            }
        }
        // A command that starts is shown, wherever the list was.
        .onChange(of: pane.running?.id) { _, running in
            guard running != nil else { return }
            follows = true
            position.scrollTo(edge: .bottom)
        }
    }
}

/// The card background every block shares.
struct BlockCardStyle: ViewModifier {
    var failed = false

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.35), in: .rect(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(failed ? Color.red.opacity(0.55) : Color.primary.opacity(0.06), lineWidth: failed ? 1.5 : 1)
            }
    }
}

/// One finished command: its command line, status, and selectable output.
struct BlockCard: View {
    let pane: PaneModel
    let block: CommandBlock
    @Environment(\.paneMenu) private var paneMenu

    /// A right click on the block: what the block offers, then what its pane does.
    private var menu: [MenuEntry] {
        pane.menu(for: block) + [.divider] + (paneMenu?() ?? [])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(block.command.isEmpty ? "—" : block.command)
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(4)
                if let note = block.note {
                    // What Swiftty did itself: said in one line, not printed as text.
                    Label(note.text, systemImage: note.symbol)
                        .font(.system(size: 12))
                        .foregroundStyle(note.isError ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                        .lineLimit(2)
                        .textSelection(.enabled)
                }
                Spacer(minLength: 12)
                if let shell = block.viaShell { ShellBadge(name: shell) }
                BlockBadge(exitCode: block.exitCode, duration: block.duration)
                // The block's own menu, for whoever doesn't right-click.
                Menu {
                    MenuEntries(entries: pane.menu(for: block))
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 18, height: 16)
                        .contentShape(.rect)
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                .foregroundStyle(.secondary)
                .help("Copy, find, run again")
            }
            if block.hiddenLines > 0 {
                // A long output shows its end; all of it opens in the viewer.
                Button {
                    pane.viewing = block
                } label: {
                    Label("\(block.hiddenLines.formatted()) earlier lines · Show All", systemImage: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.glass)
                .controlSize(.small)
            }
            if !block.preview.isEmpty {
                OutputText(text: block.preview, menu: { menu }, links: pane.linkActions(ownsOpenAndCopy: true))
            }
        }
        .modifier(BlockCardStyle(failed: block.failed))
        .contextMenu { MenuEntries(entries: menu) }
    }
}

/// The running command: a live view of the terminal rows it has written so far.
struct LiveBlockCard: View {
    let pane: PaneModel
    let record: CommandRecord

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(record.command.isEmpty ? "Running" : record.command)
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .lineLimit(2)
                Spacer(minLength: 12)
                if let shell = record.viaShell { ShellBadge(name: shell) }
                ProgressView().controlSize(.mini)
            }
            TerminalHost(pane: pane, rows: pane.liveRows)
                .animation(nil, value: pane.liveRows)
        }
        .modifier(BlockCardStyle())
    }
}

/// Marks a command that ran inside a real shell instead of being started by Swiftty itself.
struct ShellBadge: View {
    let name: String

    var body: some View {
        Text(name)
            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
            .foregroundStyle(.purple)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(.purple.opacity(0.12), in: .capsule)
            .help("This line ran in \(name), with this tab's folder and variables")
    }
}

/// Exit status and duration of a finished command.
struct BlockBadge: View {
    let exitCode: Int32?
    let duration: TimeInterval?

    var body: some View {
        if exitCode != nil || duration != nil {
            HStack(spacing: 5) {
                if let code = exitCode, code != 0 {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
                    Text("\(code)").monospacedDigit()
                } else if exitCode != nil {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                }
                if let duration {
                    Text(Self.format(duration)).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            .font(.system(size: 10.5, weight: .medium))
            .padding(.horizontal, 7).padding(.vertical, 2)
            .glassEffect(.regular, in: .capsule)
        }
    }

    static func format(_ t: TimeInterval) -> String {
        if t < 1 { return String(format: "%.0f ms", t * 1000) }
        if t < 60 { return String(format: "%.1f s", t) }
        return String(format: "%d:%02d", Int(t) / 60, Int(t) % 60)
    }
}

/// Where the prompt's first line starts: the chevron sits on it, whatever is above it.
private extension VerticalAlignment {
    private enum CommandLine: AlignmentID {
        static func defaultValue(in context: ViewDimensions) -> CGFloat { context[.top] }
    }
    static let commandLine = VerticalAlignment(CommandLine.self)
}

/// Where the prompt's text field is in the bar, for the completion list to start at the caret.
private struct PromptFieldBounds: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = value ?? nextValue()
    }
}

/// The floating glass prompt: context chips over a native text field.
struct PromptBar: View {
    let pane: PaneModel
    let controller: PromptController

    /// How the bar makes room for the argument hints.
    static let hintAnimation = Animation.snappy(duration: 0.18)

    /// Space between the bar's rows.
    static let rowSpacing: CGFloat = 8

    var body: some View {
        VStack(alignment: .leading, spacing: Self.rowSpacing) {
            if pane.hasShelf {
                // What runs minimised, and the ports that are forwarded: chips of their own, above the bar.
                Shelf(pane: pane)
                    .padding(.horizontal, 12)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            bar
        }
        .animation(.snappy(duration: 0.25), value: pane.hasShelf)
    }

    /// The glass bar: the pills, and the command line or the running command.
    private var bar: some View {
        VStack(alignment: .leading, spacing: 0) {
            ContextChips(pane: pane)
                .padding(.bottom, Self.rowSpacing)
            if let running = pane.running, pane.shellState == .running {
                RunningRow(pane: pane, command: running)
            } else {
                HStack(alignment: .commandLine, spacing: 8) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.tint)
                        .frame(height: PromptTextView.lineHeight)
                    VStack(alignment: .leading, spacing: 0) {
                        // Above the command line, so the line itself never moves when hints
                        // come and go: the bar grows upward.
                        HintSlot(help: controller.argumentHelp)
                        HStack(alignment: .top, spacing: 8) {
                            PromptField(controller: controller)
                                .anchorPreference(key: PromptFieldBounds.self, value: .bounds) { $0 }
                            PromptHint(pane: pane, plan: controller.plan)
                        }
                        .alignmentGuide(.commandLine) { $0[.top] }
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
        .overlayPreferenceValue(PromptFieldBounds.self) { field in
            GeometryReader { bar in
                if controller.isShowingCompletions, let field {
                    // Above the bar, starting at the caret, kept inside the bar's width.
                    let width = min(CompletionList.width(of: controller.listing), bar.size.width)
                    let wanted = bar[field].minX + controller.caretX - CompletionList.lead
                    let x = min(max(0, wanted), bar.size.width - width)
                    let gap = CompletionList.gap
                    // (Laid over the bar's own area, so the list takes no room of its own:
                    // its bottom edge is put a little above the bar's top one.)
                    Color.clear.overlay(alignment: .topLeading) {
                        CompletionList(controller: controller, width: width)
                            // (Older commands are another list, which starts at its end.)
                            .id(controller.listing)
                            .alignmentGuide(.leading) { _ in -x }
                            .alignmentGuide(.top) { $0[.bottom] + gap }
                            .transition(.scale(scale: 0.96, anchor: .bottomLeading).combined(with: .opacity))
                    }
                }
            }
        }
        .animation(.snappy(duration: 0.2), value: controller.isShowingCompletions)
        .animation(.snappy(duration: 0.25), value: pane.shellState)
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
        // On the whole bar, outline included: it grows upward as one piece, so the command
        // line at its bottom stays exactly where it is while the pills rise.
        .animation(Self.hintAnimation, value: controller.argumentHelp != nil)
    }
}

/// The status pills above the prompt: whatever the enabled plugins have to say
/// about the shell (folder, git branch, conda environment, last exit status, …).
struct ContextChips: View {
    let pane: PaneModel

    var body: some View {
        let pills = pane.pills
        HStack(spacing: 6) {
            ForEach(pills) { pill in
                Chip(pill: pill, pane: pane)
                    .layoutPriority(pill.shrinks ? 0 : 1)
                    .transition(.scale(scale: 0.9).combined(with: .opacity))
            }
            Spacer(minLength: 0)
        }
        .animation(.snappy, value: pills)
    }
}

struct Chip: View {
    let pill: StatusPill
    var pane: PaneModel?
    @State private var hovering = false

    var body: some View {
        if pill.run != nil, let pane {
            // A pill that does something: a click runs its command in the tab.
            Button { pane.run(pill: pill) } label: {
                label.background(.primary.opacity(hovering ? 0.1 : 0), in: .capsule)
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
        } else {
            label
        }
    }

    private var label: some View {
        Label(pill.text, systemImage: pill.symbol)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(pill.tint.color)
            .lineLimit(1)
            .truncationMode(.head)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(.quaternary.opacity(0.6), in: .capsule)
            .contentTransition(.opacity)
            .help(pill.help ?? pill.text)
    }
}

extension StatusPill.Tint {
    var color: Color {
        switch self {
        case .secondary: .secondary
        case .accent: .accentColor
        case .red: .red
        case .orange: .orange
        case .yellow: .yellow
        case .green: .green
        case .blue: .blue
        case .purple: .purple
        }
    }
}

/// The room the argument hints take in the prompt bar. It is always there, zero tall
/// without a hint, and opens upward: the hint row is pinned to its bottom edge, right
/// above the command line, so it is uncovered in place instead of sliding across the line.
struct HintSlot: View {
    let help: CompletionEngine.ArgumentHelp?

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            if let help {
                // (It fades as the slot closes over it.)
                ArgumentHelpRow(help: help)
                    .padding(.bottom, PromptBar.rowSpacing)
                    .transition(.opacity)
            }
        }
        .frame(height: help == nil ? 0 : ArgumentHelpRow.height + PromptBar.rowSpacing, alignment: .bottomLeading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipped()
    }
}

/// Above the command line: the command laid out as chips, one per argument. Arguments already
/// typed show their value, the one being typed is lit, the ones to come are outlined
/// (dashed when they can be left out), and a line says what the current one is.
/// Comes from the plugins' argument hints.
struct ArgumentHelpRow: View {
    let help: CompletionEngine.ArgumentHelp

    static let height: CGFloat = 24

    var body: some View {
        HStack(spacing: 6) {
            Text(verbatim: help.command.joined(separator: " "))
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize()
            ForEach(Array(help.slots.enumerated()), id: \.offset) { _, slot in
                ArgumentChip(slot: slot)
                    .transition(.scale(scale: 0.85).combined(with: .opacity))
            }
            if let summary = help.summary {
                HStack(spacing: 8) {
                    Capsule().fill(.tertiary).frame(width: 1.5, height: 12)
                    Text(verbatim: summary)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .contentTransition(.opacity)
                }
                .padding(.leading, 4)
            }
            Spacer(minLength: 0)
        }
        .frame(height: Self.height)
        .animation(.snappy(duration: 0.22), value: help)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Arguments: \(help.signature)" + (help.summary.map { ". " + $0 } ?? ""))
    }
}

/// One argument of the command being typed.
struct ArgumentChip: View {
    let slot: CompletionEngine.ArgumentHelp.Slot

    private var isCurrent: Bool { slot.state == .current }
    private var isFilled: Bool { slot.state == .filled || (isCurrent && !slot.values.isEmpty && slot.repeats) }

    var body: some View {
        HStack(spacing: 5) {
            if let option = slot.option {
                // An option's own spelling leads its chip: -m | message
                Text(verbatim: option)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(isCurrent ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                if !slot.name.isEmpty {
                    Capsule().fill(isCurrent ? AnyShapeStyle(.tint.opacity(0.35)) : AnyShapeStyle(.tertiary)).frame(width: 1, height: 12)
                }
            }
            if !slot.name.isEmpty, !(slot.option != nil && slot.state == .filled) {
                Image(systemName: slot.state == .filled ? "checkmark" : slot.symbol)
                    .font(.system(size: slot.state == .filled ? 8.5 : 10, weight: .semibold))
                    .foregroundStyle(iconStyle)
                    .frame(width: 12)
                    .contentTransition(.symbolEffect(.replace))
                label
            } else if slot.option != nil, let value = slot.values.last {
                // An option given earlier: -p | 8080:80
                Text(verbatim: value)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.primary.opacity(0.85))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 120)
            }
            if slot.repeats, slot.values.count > 1 || (isCurrent && !slot.values.isEmpty) {
                // How many values a repeating argument has so far.
                Text(verbatim: "\(slot.values.count)")
                    .font(.system(size: 9.5, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(isCurrent ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
                    .padding(.horizontal, 5)
                    .frame(height: 14)
                    .background(isCurrent ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary), in: .capsule)
                    .contentTransition(.numericText())
            } else if slot.repeats, slot.state != .filled {
                Image(systemName: "plus")
                    .font(.system(size: 7.5, weight: .bold))
                    .foregroundStyle(isCurrent ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 22)
        .background(background, in: .capsule)
        .overlay {
            Capsule().strokeBorder(border, style: StrokeStyle(lineWidth: isCurrent ? 1.2 : 1, dash: dashed ? [3, 2.5] : []))
        }
        .fixedSize()
        .help(tooltip)
    }

    /// The value typed into a filled slot (its name in small type before it), or the
    /// name of one still to fill.
    @ViewBuilder private var label: some View {
        if slot.state == .filled, let value = slot.values.last {
            Text(verbatim: slot.name)
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
            Text(verbatim: value)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.primary.opacity(0.85))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 150)
        } else {
            Text(verbatim: slot.name)
                .font(.system(size: 11.5, weight: isCurrent ? .semibold : .regular))
                .foregroundStyle(isCurrent ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            if slot.optional, isCurrent {
                Text("optional")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.tint.opacity(0.7))
            }
        }
    }

    private var iconStyle: AnyShapeStyle {
        switch slot.state {
        case .filled: AnyShapeStyle(.green)
        case .current: AnyShapeStyle(.tint)
        case .upcoming: AnyShapeStyle(.tertiary)
        }
    }

    private var background: AnyShapeStyle {
        switch slot.state {
        case .filled: AnyShapeStyle(.quaternary.opacity(0.7))
        case .current: AnyShapeStyle(.tint.opacity(0.16))
        case .upcoming: AnyShapeStyle(.clear)
        }
    }

    private var border: AnyShapeStyle {
        switch slot.state {
        case .filled: AnyShapeStyle(.clear)
        case .current: AnyShapeStyle(.tint.opacity(0.75))
        case .upcoming: AnyShapeStyle(.secondary.opacity(0.35))
        }
    }

    /// An argument that can be left out has a dashed outline while it is still to come.
    private var dashed: Bool { slot.optional && slot.state == .upcoming }

    private var tooltip: String {
        var parts = [slot.name.isEmpty ? (slot.option ?? "") : slot.name]
        if slot.optional { parts.append("can be left out") }
        if slot.repeats { parts.append("takes any number of values") }
        if !slot.values.isEmpty { parts.append("typed: " + slot.values.joined(separator: " ")) }
        return parts.joined(separator: " · ")
    }
}

/// Beside the prompt: how the line will run when Return is pressed, worked out as it is typed.
struct PromptHint: View {
    let pane: PaneModel
    let plan: ShellPlan

    /// When the command's name can mean several things (an alias, Swiftty's own command,
    /// programs of that name): which one this is, and how to get to the next.
    private var others: String {
        guard let choices = plan.choices, choices.count > 1 else { return "" }
        return " · \(plan.choice + 1) of \(choices.count), ⌥⇥ next"
    }

    /// The keys of Shell › Run in the person's shell, when it has any.
    private var runInShell: String? { AppSettings.shared.shortcuts.shortcut(for: .runInShell)?.display }

    private var content: (symbol: String, text: String, tint: Color)? {
        if pane.status == .starting { return ("hourglass", "Reading your environment…", .secondary) }
        let shell = pane.context.shellName
        switch plan.action {
        case "run":
            var text = pane.shell.abbreviated(plan.path ?? "")
            if let alias = plan.alias { text = "alias for " + alias }
            text += others
            if let files = plan.globbed, files > 0 { text += " · \(files) of \(plan.argc) arguments from * ?" }
            return ("play.fill", text, .secondary)
        case "builtin":
            let what = ["cd": "Change folder", "edit": "Open in Swiftty's editor", "view": "Show in Swiftty's viewer",
                        "browse": "Browse the folder's files"]
            // (For `ssh host` the other meaning is the ssh program, which has a key of its own.)
            if plan.offersProgram { return ("swift", "Opens a tab on the host · ⇧↩ runs ssh here", .secondary) }
            if plan.name == "exit", let message = plan.message { return ("swift", message, .secondary) }
            return ("swift", (what[plan.name ?? ""] ?? "Swiftty's own \(plan.name ?? "command")") + others, .secondary)
        case "assign":
            return ("equal.circle", "Sets " + (plan.names ?? []).joined(separator: ", "), .secondary)
        case "shell":
            return ("terminal", "Runs in \(shell): \(plan.message ?? "")", .purple)
        case "notFound":
            return ("xmark.circle.fill", (plan.message ?? "Can't run this") + (runInShell.map { " · \($0) tries \(shell)" } ?? ""), .red)
        case "incomplete":
            return ("ellipsis.circle", plan.message ?? "Unfinished", .orange)
        default:
            return nil
        }
    }

    var body: some View {
        if let content {
            Label(content.text, systemImage: content.symbol)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(content.tint)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 320, alignment: .trailing)
                .frame(height: PromptTextView.lineHeight)
                .contentTransition(.opacity)
                .animation(.snappy(duration: 0.15), value: content.text)
                .help(plan.offersProgram
                      ? "Return connects to the host in a tab of Swiftty's own. ⇧Return runs the ssh program in this tab."
                      : "Return runs the line this way." + (runInShell.map { " \($0) runs it in \(pane.context.shellName)." } ?? ""))
        }
    }
}

/// In place of the prompt while a tab is on its way to another machine: what is happening,
/// or the question whether Swiftty may put its backend there.
struct ConnectionBar: View {
    let pane: PaneModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch pane.status {
            case .offer(let offer):
                OfferView(pane: pane, offer: offer)
            case .connecting(let what):
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(verbatim: what).font(.callout)
                }
            case .failed(let why):
                Label {
                    Text(verbatim: why).font(.callout).foregroundStyle(.secondary)
                } icon: {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                }
            case .starting, .live:
                EmptyView()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
    }
}

/// "Install Swiftty's backend on this server?" Return installs, Escape uses the server's own shell.
struct OfferView: View {
    let pane: PaneModel
    let offer: PaneModel.Offer
    @Environment(\.isCommandPane) private var isFocused

    private var details: String {
        // (Its size is said when it is known.)
        let size = offer.bytes.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) + ", " } ?? ""
        return "With it, tabs on \(offer.host) get Swiftty's prompt, blocks and completion instead of the server's own shell. "
            + "It is one file (\(size)for \(offer.system)), copied over this ssh connection to ~/\(SSH.backendPath). "
            + "Nothing else is changed, and it only runs while a tab uses it."
    }

    var body: some View {
        Text(verbatim: "Install Swiftty's backend on \(offer.host)?")
            .font(.system(size: 13, weight: .semibold))
        Text(verbatim: details)
            .font(.callout)
            .foregroundStyle(.secondary)
            .lineLimit(4)
        HStack(spacing: 10) {
            Button("Install") { pane.acceptOffer() }
                .buttonStyle(.glassProminent)
                .keyboardShortcut(isFocused ? .defaultAction : nil)
            Text(verbatim: "Return").font(.caption).foregroundStyle(.tertiary)
            Button("Use Its Own Shell") { pane.declineOffer() }
                .buttonStyle(.glass)
                .keyboardShortcut(isFocused ? .cancelAction : nil)
            Text(verbatim: "Esc").font(.caption).foregroundStyle(.tertiary)
        }
    }
}

/// Shown in place of the field while a command runs.
struct RunningRow: View {
    let pane: PaneModel
    let command: CommandRecord

    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.mini)
            Text(command.command.isEmpty ? "Running…" : command.command)
                .font(.system(size: 13, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer()
            // The program goes on, on the shelf; the prompt is free for the next command.
            Button { pane.minimise() } label: {
                Label("Minimise", systemImage: "arrow.down.right.and.arrow.up.left")
            }
            .disabled(!pane.canMinimise)
            .help("Keep the program running as a chip above the prompt" + AppSettings.shared.hint(.minimise))
            // From outside the program: it works even when the program ignores ⌃C.
            Button { pane.stop(.terminate) } label: {
                Label("Stop", systemImage: "stop.fill")
            }
            .help("Ask the program to end" + AppSettings.shared.hint(.stop))
            Button { pane.stop(.kill) } label: {
                Label {
                    Text("Kill")
                } icon: {
                    Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
                }
            }
            .help("End the program at once, without letting it clean up" + AppSettings.shared.hint(.kill))
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.capsule)
        .controlSize(.small)
        .labelStyle(.titleAndIcon)
        .frame(minHeight: 18)
    }
}

/// The list above the command line, a glass panel: completions, starting at the caret, or
/// the older commands ↑ goes through, starting where the line does.
struct CompletionList: View {
    let controller: PromptController
    let width: CGFloat

    /// How wide the list would like to be: a command is longer than a word of one.
    static func width(of listing: PromptController.Listing) -> CGFloat {
        switch listing {
        case .completions: 340
        case .history: 560
        }
    }
    /// The room between the list and the bar it sits above.
    static let gap: CGFloat = 8
    /// How far left of the caret the list starts: its rows' contents then begin at the caret.
    static let lead = padding + CompletionRow.padding
    private static let padding: CGFloat = 5
    private static let rowSpacing: CGFloat = 1
    /// As tall as its rows, up to a height past which it scrolls.
    private static let maxHeight: CGFloat = 260
    private var height: CGFloat {
        min(CGFloat(controller.items.count) * (CompletionRow.height + Self.rowSpacing) + Self.padding * 2, Self.maxHeight)
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Self.rowSpacing) {
                    ForEach(Array(controller.items.enumerated()), id: \.offset) { i, item in
                        CompletionRow(item: item, selected: i == controller.selection)
                            .id(i)
                            .transaction { $0.animation = nil }
                            .contentShape(Rectangle())
                            .onTapGesture { controller.pick(i) }
                    }
                }
                .padding(Self.padding)
            }
            .scrollIndicators(.never)
            // The newest command is the last row, and the one ↑ brings up first.
            .defaultScrollAnchor(controller.listing == .history ? .bottom : .top)
            .onChange(of: controller.selection) { _, i in
                guard let i else { return }
                withAnimation(.snappy(duration: 0.15)) { proxy.scrollTo(i, anchor: .center) }
            }
        }
        .frame(width: width, height: height)
        .glassEffect(.regular, in: .rect(cornerRadius: 12))
    }
}

struct CompletionRow: View {
    let item: Completion
    let selected: Bool

    static let height: CGFloat = 25
    static let padding: CGFloat = 8

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: item.kind.symbol)
                .font(.system(size: 11))
                .frame(width: 16)
                .foregroundStyle(selected ? .white : .secondary)
            Text(item.display)
                .font(.system(size: 12.5, design: .monospaced))
                .lineLimit(1)
                .layoutPriority(1)
            Spacer(minLength: 8)
            if let detail = item.detail {
                Text(detail).font(.caption).lineLimit(1)
                    .foregroundStyle(selected ? AnyShapeStyle(.white.opacity(0.8)) : AnyShapeStyle(.secondary))
            }
        }
        .padding(.horizontal, Self.padding)
        .frame(height: Self.height)
        .foregroundStyle(selected ? .white : .primary)
        .background(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 7))
    }
}

