import AppKit
import SwiftUI

/// The native command prompt: a real NSTextView, so editing, selection,
/// undo, ⌥/⌘ navigation, services and input methods all work as on macOS.
///
/// It shows a `PromptController`'s text, and the controller is its delegate: what is
/// typed, where the caret is and which command a key stands for are told there.
final class PromptTextView: NSTextView {
    static let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
    /// Room above and below the text.
    static let verticalInset: CGFloat = 2
    /// How tall a line of the prompt is with that room: what sits beside the first line
    /// (the chevron, the hint) is centred on it.
    static let lineHeight = NSLayoutManager().defaultLineHeight(for: font) + verticalInset * 2

    /// Inline suggestion shown after the caret (from history).
    var suggestion: String? { didSet { if suggestion != oldValue { needsDisplay = true } } }

    /// What the next argument is ("‹branch›"), shown after the caret when nothing is typed for
    /// it yet and history has no suggestion. Unlike a suggestion, → doesn't insert it.
    var placeholder: String? { didSet { if placeholder != oldValue { needsDisplay = true } } }

    /// How the text is coloured (the command name, quotes, variables).
    var coloring: PromptController.Coloring? { didSet { if coloring != oldValue { applyColoring() } } }

    /// The keyboard belongs to the prompt: it takes it when that becomes so, and when it
    /// comes into its window while that is so.
    var isKeyboardTarget = false { didSet { if isKeyboardTarget, !oldValue { takePromptKeyboard() } } }

    /// Only the view the controller shows its text in takes the keyboard: one that is on
    /// its way out (the prompt bar leaves with an animation, and a quick command brings
    /// the next one in before it is gone) doesn't.
    private func takePromptKeyboard() {
        if controller?.view === self { takeKeyboard() }
    }

    /// ⇧ is held in the key press being handled.
    var shiftHeld: Bool { key?.modifierFlags.contains(.shift) == true }

    /// The text is another (typed, or set from outside): its height may be too, so whoever
    /// lays the prompt out asks for its size again.
    func textChanged() {
        enclosingScrollView?.invalidateIntrinsicContentSize()
    }

    /// The pane's right-click menu, shown after the text's own (Cut, Copy, Paste).
    var paneMenu: (@MainActor () -> [MenuEntry])?

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event) ?? NSMenu()
        if let entries = paneMenu?() { menu.add(entries) }
        return menu
    }

    private var controller: PromptController? { delegate as? PromptController }
    /// The key press being handled, while one is.
    private var key: NSEvent?

    /// A prompt on a controller's text. The text is the controller's own storage, so the
    /// view is given a layout manager and a text container of its own on it (TextKit 1,
    /// which the colours and the grey suggestion are drawn with).
    static func make(on controller: PromptController) -> PromptTextView {
        let layout = NSLayoutManager()
        controller.storage.addLayoutManager(layout)
        // The container's width is set when the text is measured, and follows the frame after.
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = false
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)

        let view = PromptTextView(frame: .zero, textContainer: container)
        view.minSize = .zero
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.isRichText = false
        view.importsGraphics = false
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isAutomaticTextCompletionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.isGrammarCheckingEnabled = false
        view.isAutomaticLinkDetectionEnabled = false
        view.smartInsertDeleteEnabled = false
        view.drawsBackground = false
        view.font = font
        view.textColor = .labelColor
        view.insertionPointColor = .controlAccentColor
        view.textContainerInset = NSSize(width: 0, height: verticalInset)
        view.typingAttributes = PromptController.attributes
        view.setAccessibilityLabel("Command")
        // The caret is where it was left (in a view that is gone by now).
        view.setSelectedRange(controller.selectedRange)
        view.delegate = controller
        return view
    }

    /// Take a view made by `make(on:)` off the controller's text again: the text stays, the
    /// view's part of the chain goes with the view.
    func detach() {
        guard let container = textContainer, let layout = container.layoutManager else { return }
        if let controller, controller.view === self { controller.view = nil }
        delegate = nil
        container.textView = nil
        layout.textStorage?.removeLayoutManager(layout)
    }

    var caret: Int { selectedRange().location }
    var caretAtEnd: Bool { selectedRange().length == 0 && caret == (string as NSString).length }

    /// Where the caret is, in this view's coordinates: asked of the layout, which knows
    /// where every character is.
    var caretRect: NSRect {
        guard let layoutManager, let textContainer else { return .zero }
        layoutManager.ensureLayout(for: textContainer)
        let glyphs = layoutManager.numberOfGlyphs
        let index = layoutManager.glyphIndexForCharacter(at: caret)
        var rect: NSRect
        if index < glyphs {
            // Before a character: at its left edge, in its line.
            let line = layoutManager.lineFragmentRect(forGlyphAt: index, effectiveRange: nil)
            rect = NSRect(x: line.minX + layoutManager.location(forGlyphAt: index).x, y: line.minY, width: 0, height: line.height)
        } else if layoutManager.extraLineFragmentTextContainer != nil {
            // After the last line break, or in an empty text: the line that is still to be typed.
            let line = layoutManager.extraLineFragmentRect
            rect = NSRect(x: layoutManager.extraLineFragmentUsedRect.minX, y: line.minY, width: 0, height: line.height)
        } else if glyphs > 0 {
            // After the last character.
            let line = layoutManager.lineFragmentRect(forGlyphAt: glyphs - 1, effectiveRange: nil)
            let last = layoutManager.boundingRect(forGlyphRange: NSRange(location: glyphs - 1, length: 1), in: textContainer)
            rect = NSRect(x: last.maxX, y: line.minY, width: 0, height: line.height)
        } else {
            rect = .zero
        }
        rect.origin.x += textContainerOrigin.x
        rect.origin.y += textContainerOrigin.y
        return rect
    }

    // MARK: Size

    /// How tall the text is when wrapped to `width`, with the room above and below it.
    /// The text is laid out at that width for the answer; the view needn't be that wide yet.
    func height(forWidth width: CGFloat) -> CGFloat {
        guard let layoutManager, let textContainer else { return Self.lineHeight }
        if textContainer.size.width != width { textContainer.size.width = width }
        layoutManager.ensureLayout(for: textContainer)
        let text = max(layoutManager.usedRect(for: textContainer).height, Self.font.boundingRectForFont.height)
        // (It is shown at the width the view has.)
        if frame.width > 0, frame.width != width { textContainer.size.width = frame.width }
        return text + Self.verticalInset * 2
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if let textContainer, newSize.width > 0, textContainer.size.width != newSize.width {
            textContainer.size.width = newSize.width
        }
    }

    // MARK: Keys

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if isKeyboardTarget { takePromptKeyboard() }
    }

    // Keys reach the controller as the commands the text system makes of them (see
    // `PromptController.perform`). Left here is what has no command.
    override func keyDown(with event: NSEvent) {
        // ⌃C, ⌃U and ⌃L. (Not while an input method is composing: every key is its then.)
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if modifiers == .control, !hasMarkedText(), let character = event.charactersIgnoringModifiers?.lowercased(),
           controller?.perform(controlKey: character, in: self) == true {
            return
        }
        key = event
        defer { key = nil }
        super.keyDown(with: event)
    }

    /// Escape, with nothing of the prompt's to dismiss (the controller was asked first): the
    /// key is offered to the window's buttons, so a Done button whose key is Escape gets it
    /// whether or not the prompt has the keys. (A text view would otherwise offer word
    /// completions; and the window itself isn't sent the key, which would leave full screen.)
    override func cancelOperation(_ sender: Any?) {
        if let key { _ = window?.performKeyEquivalent(with: key) }
    }

    // MARK: Colours

    /// Colour parts of the text without touching the text itself or its undo history.
    private func applyColoring() {
        guard let layoutManager else { return }
        let length = (string as NSString).length
        layoutManager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: NSRange(location: 0, length: length))
        guard let coloring else { return }
        let command: NSColor = switch coloring.action {
        case "notFound": .systemRed
        case "shell": .systemPurple
        default: .systemGreen
        }
        for span in coloring.spans where span.len > 0 && span.loc >= 0 && span.loc + span.len <= length {
            let color: NSColor = switch span.kind {
            case "command": command
            case "option": .systemTeal
            case "string": .systemOrange
            case "variable", "assignment": .systemBlue
            default: .systemPurple
            }
            layoutManager.addTemporaryAttribute(.foregroundColor, value: color, forCharacterRange: NSRange(location: span.loc, length: span.len))
        }
    }

    // MARK: Inline suggestion

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard caretAtEnd, window?.firstResponder === self else { return }
        var shown = suggestion ?? ""
        // The argument's placeholder only where a new word starts.
        if shown.isEmpty, let placeholder, string.isEmpty == false, string.hasSuffix(" ") { shown = placeholder }
        guard !shown.isEmpty else { return }
        let caret = caretRect
        let line = shown.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? shown
        (line as NSString).draw(at: NSPoint(x: caret.minX + 1, y: caret.minY),
                                withAttributes: [.font: Self.font, .foregroundColor: NSColor.tertiaryLabelColor])
    }
}

/// SwiftUI wrapper for the prompt: the text view, in a scroll view of its own, so a
/// command of more lines than there is room for can still be seen and edited to its end.
struct PromptField: NSViewRepresentable {
    let controller: PromptController
    @Environment(\.keyboardTarget) private var keyboardTarget
    @Environment(\.paneMenu) private var paneMenu

    /// The prompt grows with its text up to this height; past it, it scrolls.
    static let maxHeight: CGFloat = 160

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = false
        scroll.hasHorizontalScroller = false
        scroll.verticalScrollElasticity = .none
        let view = PromptTextView.make(on: controller)
        scroll.documentView = view
        controller.view = view
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? PromptTextView else { return }
        view.suggestion = controller.suggestion
        view.placeholder = controller.argumentHelp?.placeholder
        view.coloring = controller.coloring
        view.isKeyboardTarget = keyboardTarget == .prompt
        view.paneMenu = paneMenu
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView scroll: NSScrollView, context: Context) -> CGSize? {
        guard let view = scroll.documentView as? PromptTextView, let width = proposal.width, width.isFinite, width > 0 else { return nil }
        return CGSize(width: width, height: min(view.height(forWidth: width), Self.maxHeight))
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: ()) {
        (scroll.documentView as? PromptTextView)?.detach()
    }
}
