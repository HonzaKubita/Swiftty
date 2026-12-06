import AppKit
import SwiftUI

/// The text field of a list that is filtered by typing (the variables list, the host
/// picker). The keys are the field's while its list is up: ↑, ↓ and Tab move in the list,
/// Return chooses, Escape closes. It is an AppKit field, which takes the keyboard the way
/// the pane's other views do (see `NSView.takeKeyboard`), and hears the keys as the
/// commands the text system makes of them.
struct FilterField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    /// The keyboard belongs to the field.
    var hasKeyboard = true
    /// ↓ and Tab (1), ↑ and ⇧Tab (-1).
    let onMove: (Int) -> Void
    let onSubmit: () -> Void
    let onCancel: () -> Void
    /// ⌘⌫, where the list has something to remove.
    var onRemove: (() -> Void)?

    final class Field: NSTextField {
        var isKeyboardTarget = false { didSet { if isKeyboardTarget, !oldValue { takeKeyboard() } } }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if isKeyboardTarget { takeKeyboard() }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var field: FilterField

        init(_ field: FilterField) { self.field = field }

        func controlTextDidChange(_ notification: Notification) {
            guard let control = notification.object as? NSTextField else { return }
            field.text = control.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            switch command {
            case #selector(NSResponder.moveDown(_:)), #selector(NSResponder.insertTab(_:)): field.onMove(1)
            case #selector(NSResponder.moveUp(_:)), #selector(NSResponder.insertBacktab(_:)): field.onMove(-1)
            case #selector(NSResponder.insertNewline(_:)): field.onSubmit()
            case #selector(NSResponder.cancelOperation(_:)): field.onCancel()
            case #selector(NSResponder.deleteToBeginningOfLine(_:)):
                guard let onRemove = field.onRemove else { return false }
                onRemove()
            default: return false
            }
            return true
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> Field {
        let view = Field()
        view.isBordered = false
        view.drawsBackground = false
        view.focusRingType = .none
        view.font = .systemFont(ofSize: 15)
        view.lineBreakMode = .byTruncatingTail
        view.cell?.isScrollable = true
        view.delegate = context.coordinator
        return view
    }

    func updateNSView(_ view: Field, context: Context) {
        context.coordinator.field = self
        if view.placeholderString != placeholder { view.placeholderString = placeholder }
        if view.stringValue != text { view.stringValue = text }
        view.isKeyboardTarget = hasKeyboard
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: Field, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite else { return nil }
        return CGSize(width: width, height: view.intrinsicContentSize.height)
    }
}

/// ⇧⌘E (or `export` alone): the tab's variables as a list instead of a wall of text.
/// Type to filter, ↑↓ to move, Return to edit the variable in the prompt, ⌘⌫ to remove it.
struct EnvironmentList: View {
    let pane: PaneModel
    @State private var query = ""
    @State private var selection = 0
    @Environment(\.keyboardTarget) private var keyboardTarget

    private var variables: [(name: String, value: String)] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        return pane.context.environment
            .filter { q.isEmpty || $0.key.lowercased().contains(q) || $0.value.lowercased().contains(q) }
            .sorted { $0.key < $1.key }
            .map { (name: $0.key, value: $0.value) }
    }

    var body: some View {
        let variables = variables
        ZStack(alignment: .top) {
            // A click outside closes it.
            Color.clear
                .contentShape(.rect)
                .onTapGesture { close() }
            list(variables)
                .padding(.top, 40)
        }
        .onChange(of: query) { selection = 0 }
    }

    private func list(_ variables: [(name: String, value: String)]) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "list.bullet.rectangle").foregroundStyle(.secondary)
                FilterField(text: $query, placeholder: "Filter \(pane.context.environment.count) variables",
                            hasKeyboard: keyboardTarget == .variables,
                            onMove: { move($0, in: variables) },
                            onSubmit: { edit(variables) },
                            onCancel: { close() },
                            onRemove: { remove(variables) })
                Text("↩ edit   ⌘⌫ remove").font(.caption).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            Divider()
            if variables.isEmpty {
                Text("No variable matches").foregroundStyle(.secondary).padding(14)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 1) {
                            ForEach(Array(variables.enumerated()), id: \.element.name) { i, variable in
                                row(variable, selected: i == selection)
                                    .id(variable.name)
                                    .contentShape(Rectangle())
                                    .onTapGesture { selection = i; edit(variables) }
                            }
                        }
                        .padding(5)
                    }
                    .frame(maxHeight: 340)
                    .onChange(of: selection) { _, i in
                        if variables.indices.contains(i) { proxy.scrollTo(variables[i].name) }
                    }
                }
            }
        }
        .frame(width: 560)
        .glassEffect(.regular, in: .rect(cornerRadius: 16))
        .shadow(color: .black.opacity(0.25), radius: 24, y: 10)
    }

    private func row(_ variable: (name: String, value: String), selected: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(variable.name)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .lineLimit(1)
                .frame(width: 190, alignment: .leading)
            Text(variable.value.isEmpty ? "empty" : variable.value)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(selected ? AnyShapeStyle(.white.opacity(0.85)) : AnyShapeStyle(.secondary))
                .lineLimit(selected ? 4 : 1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .foregroundStyle(selected ? .white : .primary)
        .background(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 8))
    }

    private func move(_ delta: Int, in variables: [(name: String, value: String)]) {
        guard !variables.isEmpty else { return }
        selection = (selection + delta + variables.count) % variables.count
    }

    /// Put `export NAME='value'` in the prompt, ready to change and run.
    private func edit(_ variables: [(name: String, value: String)]) {
        guard variables.indices.contains(selection) else { return }
        let variable = variables[selection]
        pane.promptText = "export \(variable.name)='" + variable.value.replacingOccurrences(of: "'", with: "'\\''") + "'"
        close()
    }

    private func remove(_ variables: [(name: String, value: String)]) {
        guard variables.indices.contains(selection) else { return }
        pane.setVariable(variables[selection].name, to: nil)
        selection = min(selection, max(variables.count - 2, 0))
    }

    /// Escape, a click outside, a variable chosen: the list goes. (The keys are then the
    /// prompt's or the running program's again, which take them.)
    private func close() {
        pane.showingEnvironment = false
    }
}

extension View {
    /// Shows the environment list over this view while `pane.showingEnvironment` is set.
    func environmentList(_ pane: PaneModel) -> some View {
        overlay(alignment: .top) {
            if pane.showingEnvironment {
                EnvironmentList(pane: pane)
                    .transition(.opacity.combined(with: .scale(scale: 0.97, anchor: .top)))
            }
        }
        .animation(.snappy(duration: 0.18), value: pane.showingEnvironment)
    }
}
