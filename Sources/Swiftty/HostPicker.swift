import SwiftUI

/// ⌘⇧T: choose the host a new tab opens on. Type to filter, ↑↓ to move, Return to open.
/// The second row (the first, when no host matches) connects to a host that is on no
/// list: the one that was typed, when it could be one.
struct HostPicker: View {
    let state: WindowState
    @Environment(AppModel.self) private var app
    @State private var query = ""
    @State private var selection = 0

    private var hosts: [HostModel] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        return app.hosts.filter {
            q.isEmpty || $0.title.lowercased().contains(q) || $0.name.lowercased().contains(q)
                || ($0.destination ?? "").lowercased().contains(q) || ($0.address ?? "").lowercased().contains(q)
        }
    }

    var body: some View {
        let hosts = hosts
        ZStack(alignment: .top) {
            // A click outside cancels.
            Color.clear
                .contentShape(.rect)
                .onTapGesture { cancel() }
            list(hosts)
                .padding(.top, 70)
        }
        .onAppear {
            app.refreshHosts()
            // Start on the host the current tab is on.
            selection = Self.rows(hosts).firstIndex { $0.id == state.selectedTab?.host.id } ?? 0
        }
        .onChange(of: query) { selection = 0 }
    }

    private func list(_ hosts: [HostModel]) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "plus.rectangle.on.rectangle").foregroundStyle(.secondary)
                // (The picker is up over the whole window: while it is, the keys are its field's.)
                FilterField(text: $query, placeholder: "New tab on…",
                            onMove: { move($0, in: hosts) },
                            onSubmit: { open(hosts) },
                            onCancel: { cancel() })
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            Divider()
            let rows = Self.rows(hosts)
            VStack(spacing: 1) {
                ForEach(Array(rows.enumerated()), id: \.element.id) { i, row in
                    Group {
                        switch row {
                        case .host(let host):
                            self.row(symbol: host.symbol, title: host.title, subtitle: host.subtitle, selected: i == selection)
                        case .connectOnce:
                            self.row(symbol: "network", title: "Connect Once…",
                                     subtitle: typedHost.map { "To \($0), without adding it to your hosts" } ?? "To a host that is not in your list",
                                     selected: i == selection)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { selection = i; open(hosts) }
                }
            }
            .padding(5)
        }
        .frame(width: 420)
        .glassEffect(.regular, in: .rect(cornerRadius: 16))
        .shadow(color: .black.opacity(0.25), radius: 24, y: 10)
    }

    enum Row: Identifiable {
        case host(HostModel)
        case connectOnce

        var id: String {
            switch self {
            case .host(let host): host.id
            case .connectOnce: "connect once"
            }
        }
    }

    /// The rows for these hosts: Connect Once comes second, after the first host (which is
    /// this Mac while nothing is typed).
    static func rows(_ hosts: [HostModel]) -> [Row] {
        var rows = hosts.map(Row.host)
        rows.insert(.connectOnce, at: min(1, rows.count))
        return rows
    }

    /// What was typed, when it could be a host to connect to.
    private var typedHost: String? {
        let typed = query.trimmingCharacters(in: .whitespaces)
        return (try? SSHConfig.NewHost(connectTo: typed, name: "typed")) == nil ? nil : typed
    }

    private func row(symbol: String, title: String, subtitle: String, selected: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).frame(width: 20)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 13, weight: .medium))
                Text(subtitle).font(.caption)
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
        let rows = hosts.count + 1
        selection = (selection + delta + rows) % rows
    }

    private func open(_ hosts: [HostModel]) {
        let rows = Self.rows(hosts)
        guard rows.indices.contains(selection) else { return }
        switch rows[selection] {
        case .host(let host):
            state.newTab(on: host)
            // (The new tab takes the keys itself when it comes on screen.)
        case .connectOnce:
            // The sheet that connects, starting from what was typed.
            state.present(.connect(ConnectRequest(connectTo: typedHost ?? "")))
        }
        state.pickingHost = false
    }

    /// Escape or a click outside: the picker goes. (The keys are the selected tab's again,
    /// which takes them.)
    private func cancel() {
        state.pickingHost = false
    }
}

extension View {
    /// Shows the host picker over this view while `state.pickingHost` is set.
    func hostPicker(_ state: WindowState?) -> some View {
        overlay(alignment: .top) {
            if let state, state.pickingHost {
                HostPicker(state: state)
                    .transition(.opacity.combined(with: .scale(scale: 0.97, anchor: .top)))
            }
        }
        .animation(.snappy(duration: 0.18), value: state?.pickingHost)
    }
}
