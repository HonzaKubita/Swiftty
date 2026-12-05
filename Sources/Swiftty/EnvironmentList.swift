import SwiftUI

/// ⇧⌘E (or `export` alone): the tab's variables as a list instead of a wall of text.
/// Type to filter, ↑↓ to move, Return to edit the variable in the prompt, ⌘⌫ to remove it.
struct EnvironmentList: View {
    let pane: PaneModel
    @State private var query = ""
    @State private var selection = 0
    @FocusState private var focused: Bool

    private var variables: [(name: String, value: String)] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        return pane.context.environment
            .filter { q.isEmpty || $0.key.lowercased().contains(q) || $0.value.lowercased().contains(q) }
            .sorted { $0.key < $1.key }
            .map { (name: $0.key, value: $0.value) }
    }

    var body: some View {
        let variables = variables
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "list.bullet.rectangle").foregroundStyle(.secondary)
                TextField("Filter \(pane.context.environment.count) variables", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 15))
                    .focused($focused)
                    .onSubmit { edit(variables) }
                    .onKeyPress(.downArrow) { move(1, in: variables); return .handled }
                    .onKeyPress(.upArrow) { move(-1, in: variables); return .handled }
                    .onKeyPress(.tab) { move(1, in: variables); return .handled }
                    .onKeyPress(.escape) { close(); return .handled }
                    .onKeyPress(.delete, phases: .down) { press in
                        guard press.modifiers.contains(.command) else { return .ignored }
                        remove(variables)
                        return .handled
                    }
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
        .onAppear { focused = true }
        .onChange(of: query) { selection = 0 }
        .onExitCommand { close() }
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

    private func close() {
        pane.showingEnvironment = false
        DispatchQueue.main.async { pane.focus() }
    }
}

extension View {
    /// Shows the environment list over this view while `pane.showingEnvironment` is set.
    func environmentList(_ pane: PaneModel) -> some View {
        overlay(alignment: .top) {
            if pane.showingEnvironment {
                ZStack(alignment: .top) {
                    Color.black.opacity(0.001)
                        .onTapGesture { pane.showingEnvironment = false }
                    EnvironmentList(pane: pane).padding(.top, 40)
                }
                .transition(.opacity.combined(with: .scale(scale: 0.97, anchor: .top)))
            }
        }
        .animation(.snappy(duration: 0.18), value: pane.showingEnvironment)
    }
}
