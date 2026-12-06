import AppKit
import SwiftUI
import TerminalKit

/// Hosts the pane's TerminalView (created once, owned by the pane).
struct TerminalHost: NSViewRepresentable {
    let pane: PaneModel
    func makeNSView(context: Context) -> TerminalView { pane.terminalView }
    func updateNSView(_ nsView: TerminalView, context: Context) {}
}

/// One terminal pane: native command blocks (or the full terminal), plus the floating prompt.
struct PaneView: View {
    let pane: PaneModel
    let isFocused: Bool
    @Environment(AppModel.self) private var app
    @State private var controller: PromptController?
    @State private var barHeight: CGFloat = 70
    @State private var size: CGSize = .zero

    var body: some View {
        ZStack(alignment: .bottom) {
            switch pane.displayMode {
            case .blocks:
                BlockList(pane: pane, bottomInset: barHeight + BlockList.spacing)
            case .terminal:
                TerminalHost(pane: pane)
            }

            if pane.status != .live && pane.status != .starting {
                ConnectionBar(pane: pane)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { barHeight = $0 }
            } else if pane.usesNativePrompt, let controller {
                PromptBar(pane: pane, controller: controller)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { barHeight = $0 }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .environmentList(pane)
        .outputViewer(pane)
        .fileBrowser(pane)
        .documentViewer(pane)
        .background(Color(nsColor: .textBackgroundColor))
        .animation(.spring(duration: 0.35, bounce: 0.15), value: pane.usesNativePrompt)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0; relayout() }
        .onChange(of: barHeight) { relayout() }
        .onChange(of: pane.usesNativePrompt) { relayout() }
        .onAppear {
            if controller == nil {
                controller = PromptController(pane: pane, history: app.history)
            }
            relayout()
            if isFocused { DispatchQueue.main.async { pane.focus() } }
        }
    }

    private func relayout() {
        pane.layout(size: size, promptHeight: barHeight)
    }
}

/// Finished commands as native cards in a native scroll view, then the running command.
struct BlockList: View {
    let pane: PaneModel
    let bottomInset: CGFloat
    @State private var position = ScrollPosition(edge: .bottom)

    /// Space between blocks, and between the newest block and the prompt.
    static let spacing: CGFloat = 10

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
            .background(OverlayScrollers())
        }
        .scrollIndicators(.automatic)
        .defaultScrollAnchor(.bottom)
        .defaultScrollAnchor(.bottom, for: .sizeChanges)
        .contentMargins(.bottom, bottomInset, for: .scrollContent)
        // The scroll bar ends where the prompt begins.
        .contentMargins(.bottom, bottomInset, for: .scrollIndicators)
        .scrollPosition($position)
        .onChange(of: pane.blocks.last?.id) {
            // A command ended: its live rows gave way to a card of another height, and the
            // list does not always follow that to its end by itself. Once now, and once
            // more when the card has settled at its real height.
            position.scrollTo(edge: .bottom)
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(300))
                position.scrollTo(edge: .bottom)
            }
        }
    }
}

/// Makes the scroll view around it draw its scroll bar over the content, whatever the
/// system setting. A scroll bar that takes room of its own ("Show scroll bars: Always", or
/// a mouse plugged in) appears when the blocks first outgrow the window and goes when they
/// are cleared, and every time the blocks would get narrower or wider. The prompt below
/// the list has a fixed width, so the two only stay in line if the list's width can't change.
private struct OverlayScrollers: NSViewRepresentable {
    func makeNSView(context: Context) -> Marker { Marker() }
    func updateNSView(_ view: Marker, context: Context) { view.apply() }

    final class Marker: NSView {
        private var observing = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
            if window != nil, !observing {
                // The scroll view takes the system's style again when the setting changes
                // (or a mouse is plugged in): put ours back once it has.
                observing = true
                NotificationCenter.default.addObserver(self, selector: #selector(styleChanged),
                                                       name: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil)
            }
        }

        @objc private func styleChanged() {
            DispatchQueue.main.async { [weak self] in self?.apply() }
        }

        func apply() {
            guard let scrollView = enclosingScrollView, scrollView.scrollerStyle != .overlay else { return }
            scrollView.scrollerStyle = .overlay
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
                OutputText(text: block.preview)
            }
        }
        .modifier(BlockCardStyle(failed: block.failed))
        .contextMenu {
            if block.hiddenLines > 0 {
                Button("Show All Output") { pane.viewing = block }
                Divider()
            }
            Button("Copy Command") { copy(block.command) }
            Button("Copy Output") { copy(block.output.plainText) }
            Button("Copy Command and Output") { copy(block.command + "\n" + block.output.plainText) }
            Divider()
            Button("Run Again") { pane.rerun(block) }
                .disabled(pane.shellState != .prompt)
        }
    }

    private func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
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
            TerminalHost(pane: pane)
                .frame(height: CGFloat(pane.liveRows) * pane.terminalView.cellSize.height)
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

/// The floating glass prompt: context chips over a native text field.
struct PromptBar: View {
    let pane: PaneModel
    @Bindable var controller: PromptController
    @State private var barWidth: CGFloat = 600

    /// How the bar makes room for the argument hints.
    static let hintAnimation: Animation = {
        #if DEBUG
        // SWIFTTY_DEBUG_SLOW: slow enough to capture frame by frame.
        if ProcessInfo.processInfo.environment["SWIFTTY_DEBUG_SLOW"] != nil { return .linear(duration: 3) }
        #endif
        return .snappy(duration: 0.18)
    }()

    /// Space between the bar's rows.
    static let rowSpacing: CGFloat = 8

    /// Where the text field starts inside the bar: padding + chevron + spacing.
    static let fieldInset: CGFloat = 14 + 11 + 8

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ContextChips(pane: pane)
                .padding(.bottom, Self.rowSpacing)
            if let running = pane.runningCommand, pane.shellState == .running {
                RunningRow(pane: pane, command: running)
            } else {
                // Above the command line, so the line itself never moves when hints come and
                // go: the bar grows upward.
                HintSlot(help: controller.argumentHelp)
                    .padding(.leading, Self.fieldInset - 14)
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.tint)
                        .frame(height: 19)
                    PromptField(pane: pane, controller: controller)
                    PromptHint(pane: pane, plan: controller.plan)
                }
            }
        }
        .onChange(of: pane.context) { controller.refreshPlan() }
        .onChange(of: pane.status) { controller.refreshPlan() }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { barWidth = $0 }
        .overlay(alignment: .topLeading) {
            if controller.isShowingCompletions {
                // Above the bar, starting at the caret, kept inside the bar's width.
                let x = min(max(0, Self.fieldInset + controller.caretX - 14), max(0, barWidth - CompletionList.width))
                CompletionList(controller: controller)
                    .offset(x: x, y: -CompletionList.height(for: controller.items.count) - 8)
                    .transition(.scale(scale: 0.96, anchor: .bottomLeading).combined(with: .opacity))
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
    /// The last hint, kept so it can fade out as the slot closes.
    @State private var last: CompletionEngine.ArgumentHelp?

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            if let shown = help ?? last {
                ArgumentHelpRow(help: shown)
                    .padding(.bottom, PromptBar.rowSpacing)
                    .opacity(help == nil ? 0 : 1)
            }
        }
        .frame(height: help == nil ? 0 : ArgumentHelpRow.height + PromptBar.rowSpacing, alignment: .bottomLeading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipped()
        .onChange(of: help, initial: true) { if let help { last = help } }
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
            return ("swift", (what[plan.name ?? ""] ?? "Swiftty's own \(plan.name ?? "command")") + others, .secondary)
        case "assign":
            return ("equal.circle", "Sets " + (plan.names ?? []).joined(separator: ", "), .secondary)
        case "shell":
            return ("terminal", "Runs in \(shell): \(plan.message ?? "")", .purple)
        case "notFound":
            return ("xmark.circle.fill", (plan.message ?? "Can't run this") + " · ⌘↩ tries \(shell)", .red)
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
                .frame(height: 19)
                .contentTransition(.opacity)
                .animation(.snappy(duration: 0.15), value: content.text)
                .help("Return runs the line this way. ⌘Return runs it in \(pane.context.shellName).")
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

    private var details: String {
        let size = ByteCountFormatter.string(fromByteCount: Int64(offer.bytes), countStyle: .file)
        return "With it, tabs on \(offer.host) get Swiftty's prompt, blocks and completion instead of the server's own shell. "
            + "It is one file (\(size), for \(offer.system)), copied over this ssh connection to ~/\(SSH.backendPath). "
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
                .keyboardShortcut(.defaultAction)
            Text(verbatim: "Return").font(.caption).foregroundStyle(.tertiary)
            Button("Use Its Own Shell") { pane.declineOffer() }
                .buttonStyle(.glass)
                .keyboardShortcut(.cancelAction)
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
            // From outside the program: it works even when the program ignores ⌃C.
            Button { pane.stop(.terminate) } label: {
                Label("Stop", systemImage: "stop.fill")
            }
            .help("Ask the program to end (⌘.)")
            Button { pane.stop(.kill) } label: {
                Label {
                    Text("Kill")
                } icon: {
                    Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
                }
            }
            .help("End the program at once, without letting it clean up (⌥⌘.)")
        }
        .buttonStyle(.glass)
        .controlSize(.small)
        .labelStyle(.titleAndIcon)
        .frame(minHeight: 18)
    }
}

/// The completion list: a glass panel anchored at the caret.
struct CompletionList: View {
    @Bindable var controller: PromptController

    static let width: CGFloat = 340
    static func height(for count: Int) -> CGFloat { min(CGFloat(count) * 26 + 10, 260) }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(Array(controller.items.enumerated()), id: \.offset) { i, item in
                        CompletionRow(item: item, selected: i == controller.selection)
                            .id(i)
                            .transaction { $0.animation = nil }
                            .contentShape(Rectangle())
                            .onTapGesture { controller.apply(item) }
                    }
                }
                .padding(5)
            }
            .scrollIndicators(.never)
            .onChange(of: controller.selection) { _, i in
                guard let i else { return }
                withAnimation(.snappy(duration: 0.15)) { proxy.scrollTo(i, anchor: .center) }
            }
        }
        .frame(width: Self.width, height: Self.height(for: controller.items.count))
        .glassEffect(.regular, in: .rect(cornerRadius: 12))
    }
}

struct CompletionRow: View {
    let item: Completion
    let selected: Bool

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
        .padding(.horizontal, 8)
        .frame(height: 25)
        .foregroundStyle(selected ? .white : .primary)
        .background(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 7))
    }
}

