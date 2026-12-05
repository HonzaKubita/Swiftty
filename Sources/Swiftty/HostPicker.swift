import SwiftUI

/// ⌘⇧T: choose the host a new tab opens on. Type to filter, ↑↓ to move, Return to open.
struct HostPicker: View {
    let state: WindowState
    @Environment(AppModel.self) private var app
    @State private var query = ""
    @State private var selection = 0
    @FocusState private var focused: Bool

    private var hosts: [HostModel] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        return app.hosts.filter {
            q.isEmpty || $0.title.lowercased().contains(q) || $0.name.lowercased().contains(q)
                || ($0.destination ?? "").lowercased().contains(q) || ($0.address ?? "").lowercased().contains(q)
        }
    }

    var body: some View {
        let hosts = hosts
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "plus.rectangle.on.rectangle").foregroundStyle(.secondary)
                TextField("New tab on…", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 15))
                    .focused($focused)
                    .onSubmit { open(hosts) }
                    .onKeyPress(.downArrow) { move(1, in: hosts); return .handled }
                    .onKeyPress(.upArrow) { move(-1, in: hosts); return .handled }
                    .onKeyPress(.tab) { move(1, in: hosts); return .handled }
                    .onKeyPress(.escape) { close(); return .handled }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            Divider()
            if hosts.isEmpty {
                Text("No host matches").foregroundStyle(.secondary).padding(14)
            } else {
                VStack(spacing: 1) {
                    ForEach(Array(hosts.enumerated()), id: \.element.id) { i, host in
                        row(host, selected: i == selection)
                            .contentShape(Rectangle())
                            .onTapGesture { selection = i; open(hosts) }
                    }
                }
                .padding(5)
            }
        }
        .frame(width: 420)
        .glassEffect(.regular, in: .rect(cornerRadius: 16))
        .shadow(color: .black.opacity(0.25), radius: 24, y: 10)
        .onAppear {
            app.refreshHosts()
            // Start on the host the current tab is on.
            selection = hosts.firstIndex { $0.id == state.selectedTab?.host.id } ?? 0
            focused = true
        }
        .onChange(of: query) { selection = 0 }
        .onExitCommand { close() }
    }

    private func row(_ host: HostModel, selected: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: host.symbol).frame(width: 20)
            VStack(alignment: .leading, spacing: 1) {
                Text(host.title).font(.system(size: 13, weight: .medium))
                Text(host.subtitle).font(.caption)
                    .foregroundStyle(selected ? AnyShapeStyle(.white.opacity(0.8)) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if selected {
                Image(systemName: "return").font(.caption).opacity(0.8)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .foregroundStyle(selected ? .white : .primary)
        .background(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 9))
    }

    private func move(_ delta: Int, in hosts: [HostModel]) {
        guard !hosts.isEmpty else { return }
        selection = (selection + delta + hosts.count) % hosts.count
    }

    private func open(_ hosts: [HostModel]) {
        guard hosts.indices.contains(selection) else { return }
        state.newTab(on: hosts[selection])
        close()
    }

    private func close() {
        state.pickingHost = false
        // Typing goes back to the terminal.
        DispatchQueue.main.async { state.selectedTab?.pane.focus() }
    }
}

extension View {
    /// Shows the host picker over this view while `state.pickingHost` is set.
    func hostPicker(_ state: WindowState?) -> some View {
        overlay(alignment: .top) {
            if let state, state.pickingHost {
                ZStack(alignment: .top) {
                    // Click outside to cancel.
                    Color.black.opacity(0.001)
                        .onTapGesture { state.pickingHost = false }
                    HostPicker(state: state).padding(.top, 70)
                }
                .transition(.opacity.combined(with: .scale(scale: 0.97, anchor: .top)))
            }
        }
        .animation(.snappy(duration: 0.18), value: state?.pickingHost)
    }
}
