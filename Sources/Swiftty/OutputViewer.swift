import AppKit
import SwiftUI
import TerminalKit

/// The whole output of one command, in a scrolling text view of its own: for output too
/// long to sit in the block list. Find with ⌘F, close with Escape, Done or a click outside.
struct OutputViewer: View {
    let pane: PaneModel
    let block: CommandBlock

    /// The keys are someone else's (a file browser open over this, another pane): so is Escape.
    @Environment(\.keyboardTarget) private var keyboardTarget
    private var isCovered: Bool { keyboardTarget != .output }

    var body: some View {
        ZStack {
            Color.black.opacity(0.25)
                .onTapGesture { close() }
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Text(verbatim: block.command)
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(block.lostStart ? "The last \(block.output.lineCount.formatted()) lines (earlier ones were not kept)"
                         : "\(block.output.lineCount.formatted()) lines")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Copy All") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(block.output.plainText, forType: .string)
                    }
                    Button("Done") { close() }
                        .keyboardShortcut(isCovered ? nil : .cancelAction)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                Divider()
                ScrollingOutput(text: block.output, opensFinding: pane.findsInViewing, onCancel: close)
            }
            .glassEffect(.regular, in: .rect(cornerRadius: 16))
            .shadow(color: .black.opacity(0.25), radius: 24, y: 10)
            .padding(.horizontal, 24)
            .padding(.top, 64)
            .padding(.bottom, 24)
        }
    }

    /// Done, Escape, a click outside: the viewer goes. (The keys are then the prompt's or
    /// the running program's again, which take them.)
    private func close() {
        pane.viewing = nil
    }
}

/// A scroll view with a text view that lays out only what is on screen, so a very long
/// output opens at once.
private struct ScrollingOutput: NSViewRepresentable {
    let text: StyledText
    /// The find bar is up from the start ("Find in Output…").
    let opensFinding: Bool
    let onCancel: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.keyboardTarget) private var keyboardTarget

    /// The output's text: it opens at its end, where a command's result is.
    final class TextView: FindingTextView {
        /// What it shows, and in which appearance's colours.
        var shown: StyledText?
        var shownDark = false
        var opensFinding = false
        private var hasOpened = false

        override func viewDidMoveToWindow() {
            // (The text takes the keys first, and the find bar's field takes them from it.)
            super.viewDidMoveToWindow()
            if window != nil, opensFinding { find(.showFindInterface) }
        }

        override func layout() {
            super.layout()
            // The first time it has its size (before that there is nowhere to scroll to).
            guard !hasOpened, window != nil, let scroll = enclosingScrollView, scroll.contentSize.height > 0 else { return }
            hasOpened = true
            scrollRangeToVisible(NSRange(location: textStorage?.length ?? 0, length: 0))
        }
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = FindingScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let view = TextView(usingTextLayoutManager: false)
        view.layoutManager?.allowsNonContiguousLayout = true
        view.minSize = .zero
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        scroll.documentView = view
        view.opensFinding = opensFinding
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.usesFindBar = true
        view.isIncrementalSearchingEnabled = true
        view.textContainerInset = NSSize(width: 14, height: 10)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? TextView else { return }
        view.onCancel = onCancel
        // The colours are the appearance's: they follow it when it changes.
        let dark = colorScheme == .dark
        if view.shown != text || view.shownDark != dark {
            view.shown = text
            view.shownDark = dark
            view.textStorage?.setAttributedString(OutputStyler.attributed(text, dark: dark))
        }
        view.isKeyboardTarget = keyboardTarget == .output
    }
}

extension View {
    /// Shows a block's whole output over this view while `pane.viewing` is set.
    func outputViewer(_ pane: PaneModel) -> some View {
        overlay {
            if let block = pane.viewing {
                OutputViewer(pane: pane, block: block)
                    .transition(.opacity)
            }
        }
        .animation(.snappy(duration: 0.18), value: pane.viewing?.id)
    }
}
