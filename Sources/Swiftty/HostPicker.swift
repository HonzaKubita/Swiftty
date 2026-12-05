import SwiftUI

/// ⌘⇧T: choose the server a new tab opens on. Type to filter, ↑↓ to move, Return to open.
struct HostPicker: View {
    let state: WindowState
    @Environment(AppModel.self) private var app
    @State private var query = ""
    @State private var selection = 0
    @FocusState private var focused: Bool

    private var servers: [ServerModel] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        return app.servers.filter { q.isEmpty || title($0).lowercased().contains(q) || $0.address.endpoint.description.lowercased().contains(q) }
    }

    var body: some View {
        let servers = servers
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "plus.rectangle.on.rectangle").foregroundStyle(.secondary)
                TextField("New tab on…", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 15))
                    .focused($focused)
                    .onSubmit { open(servers) }
                    .onKeyPress(.downArrow) { move(1, in: servers); return .handled }
                    .onKeyPress(.upArrow) { move(-1, in: servers); return .handled }
                    .onKeyPress(.tab) { move(1, in: servers); return .handled }
                    .onKeyPress(.escape) { close(); return .handled }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            Divider()
            if servers.isEmpty {
                Text("No server matches").foregroundStyle(.secondary).padding(14)
            } else {
                VStack(spacing: 1) {
                    ForEach(Array(servers.enumerated()), id: \.element.id) { i, server in
                        row(server, selected: i == selection)
                            .contentShape(Rectangle())
                            .onTapGesture { selection = i; open(servers) }
                    }
                }
                .padding(5)
            }
        }
        .frame(width: 420)
        .glassEffect(.regular, in: .rect(cornerRadius: 16))
        .shadow(color: .black.opacity(0.25), radius: 24, y: 10)
        .onAppear {
            // Start on the server the current tab is on.
            selection = servers.firstIndex { $0.id == state.selectedTab?.serverId } ?? 0
            focused = true
        }
        .onChange(of: query) { selection = 0 }
        .onExitCommand { close() }
    }

    private func row(_ server: ServerModel, selected: Bool) -> some View {
        let connected = server.connection == .connected
        return HStack(spacing: 10) {
            Image(systemName: server.isLocal ? "laptopcomputer" : "server.rack").frame(width: 20)
            VStack(alignment: .leading, spacing: 1) {
                Text(title(server)).font(.system(size: 13, weight: .medium))
                Text(subtitle(server)).font(.caption)
                    .foregroundStyle(selected ? AnyShapeStyle(.white.opacity(0.8)) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if selected && connected {
                Image(systemName: "return").font(.caption).opacity(0.8)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .foregroundStyle(selected ? .white : .primary)
        .background(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 9))
        .opacity(connected ? 1 : 0.5)
    }

    private func title(_ server: ServerModel) -> String { server.isLocal ? "This Mac" : server.name }

    private func subtitle(_ server: ServerModel) -> String {
        switch server.connection {
        case .connected: server.isLocal ? server.name : server.address.endpoint.description
        case .connecting, .idle: "Connecting…"
        case .failed: "Not connected"
        }
    }

    private func move(_ delta: Int, in servers: [ServerModel]) {
        guard !servers.isEmpty else { return }
        selection = (selection + delta + servers.count) % servers.count
    }

    private func open(_ servers: [ServerModel]) {
        guard servers.indices.contains(selection) else { return }
        let server = servers[selection]
        guard server.connection == .connected else {
            NSSound.beep()
            return
        }
        state.newTab(on: server)
        close()
    }

    private func close() {
        state.pickingHost = false
        // Typing goes back to the terminal.
        DispatchQueue.main.async { state.selectedTab.flatMap { app.focusedPane(in: $0) }?.focus() }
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
