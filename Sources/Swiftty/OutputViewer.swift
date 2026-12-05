import AppKit
import SwiftUI
import TerminalKit

/// The whole output of one command, in a scrolling text view of its own: for output too
/// long to sit in the block list. Find with ⌘F, close with Escape.
struct OutputViewer: View {
    let pane: PaneModel
    let block: CommandBlock

    var body: some View {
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
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            Divider()
            ScrollingOutput(text: block.output)
        }
        .glassEffect(.regular, in: .rect(cornerRadius: 16))
        .shadow(color: .black.opacity(0.25), radius: 24, y: 10)
        .onExitCommand { close() }
    }

    private func close() {
        pane.viewing = nil
        DispatchQueue.main.async { pane.focus() }
    }
}

/// A scroll view with a text view that lays out only what is on screen, so a very long
/// output opens at once.
private struct ScrollingOutput: NSViewRepresentable {
    let text: StyledText
    @Environment(\.colorScheme) private var colorScheme

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = FindingScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        // A text view that answers ⌘F itself.
        let view = FindingTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        view.minSize = .zero
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        scroll.documentView = view
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.usesFindBar = true
        view.isIncrementalSearchingEnabled = true
        view.textContainerInset = NSSize(width: 14, height: 10)
        view.layoutManager?.allowsNonContiguousLayout = true
        view.textStorage?.setAttributedString(OutputStyler.attributed(text, dark: colorScheme == .dark))
        // Open at the end, where a command's result is, with the keys going to the text.
        // (Once the view is in its window and has its size; before that there is nowhere to scroll.)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            view.scrollRangeToVisible(NSRange(location: view.textStorage?.length ?? 0, length: 0))
            view.window?.makeFirstResponder(view)
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {}
}

extension View {
    /// Shows a block's whole output over this view while `pane.viewing` is set.
    func outputViewer(_ pane: PaneModel) -> some View {
        overlay {
            if let block = pane.viewing {
                ZStack {
                    Color.black.opacity(0.25)
                        .onTapGesture { pane.viewing = nil }
                    OutputViewer(pane: pane, block: block)
                        .padding(.horizontal, 24)
                        .padding(.top, 64)
                        .padding(.bottom, 24)
                }
                .transition(.opacity)
            }
        }
        .animation(.snappy(duration: 0.18), value: pane.viewing?.id)
    }
}
