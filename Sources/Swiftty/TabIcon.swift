import SwiftUI

/// The icons a tab can be given: system symbols, by name. A tab's icon is one of these
/// names (or any symbol's), drawn like the rest of the tab.
enum TabIcon {
    /// What the picker shows for a tab that has no icon yet.
    static let standard = "terminal"

    /// The symbols offered in the picker.
    static let symbols = [
        // The work
        "terminal", "chevron.left.forwardslash.chevron.right", "curlybraces", "hammer",
        "wrench.and.screwdriver", "ladybug", "flask", "play",
        // Machines and data
        "server.rack", "cpu", "memorychip", "externaldrive",
        "cylinder.split.1x2", "network", "globe", "cloud",
        "desktopcomputer", "laptopcomputer", "antenna.radiowaves.left.and.right", "lock.shield",
        // Files and notes
        "folder", "doc.text", "book", "tray.full",
        "shippingbox", "archivebox", "chart.line.uptrend.xyaxis", "list.bullet",
        // Places
        "house", "building.2", "briefcase", "graduationcap",
        // Other
        "gearshape", "bolt", "flame", "leaf",
        "star", "heart", "flag", "bell",
    ]
}

/// Picks a symbol for a tab's icon.
struct TabIconPicker: View {
    @Bindable var tab: TabModel

    private static let cellSize: CGFloat = 32
    private static let columns = Array(repeating: GridItem(.fixed(cellSize), spacing: 6), count: 8)

    private var icon: String { tab.icon ?? TabIcon.standard }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .symbolVariant(.fill)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(.tint, in: .circle)
                Text(verbatim: tab.title)
                    .font(.headline)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button("Remove") { tab.icon = nil }
                    .disabled(tab.icon == nil)
                    .help("Show the tab without an icon of its own")
            }

            Divider()

            LazyVGrid(columns: Self.columns, spacing: 6) {
                ForEach(TabIcon.symbols, id: \.self) { symbol in
                    SymbolCell(symbol: symbol, isSelected: tab.icon == symbol, size: Self.cellSize) {
                        tab.icon = symbol
                    }
                }
            }
        }
        .padding(16)
        .fixedSize()
    }

    private struct SymbolCell: View {
        let symbol: String
        let isSelected: Bool
        let size: CGFloat
        let action: () -> Void
        @State private var isHovered = false

        var body: some View {
            Button(action: action) {
                Image(systemName: symbol)
                    .symbolVariant(.fill)
                    .font(.system(size: size * 0.44, weight: .semibold))
                    .foregroundStyle(isSelected ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
                    .frame(width: size, height: size)
                    .background {
                        if isSelected {
                            Circle().fill(.tint)
                        } else if isHovered {
                            Circle().fill(.quaternary)
                        }
                    }
                    .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .onHover { isHovered = $0 }
            .help(symbol)
            .accessibilityLabel(symbol)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
        }
    }
}

extension View {
    /// Shows a tab's icon picker from this view while the window says it is up here.
    func tabIconPicker(state: WindowState, tab: TabModel, place: WindowState.Renaming.Place, arrowEdge: Edge) -> some View {
        let spot = WindowState.Renaming(tab: tab, place: place)
        return popover(isPresented: Binding(get: { state.pickingIcon == spot },
                                            set: { if !$0, state.pickingIcon == spot { state.pickingIcon = nil } }),
                       arrowEdge: arrowEdge) {
            TabIconPicker(tab: tab)
        }
    }
}
