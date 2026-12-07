import AppKit
import SwiftUI

/// One line of a menu that both SwiftUI and AppKit show: a pane's right-click menu comes up
/// from SwiftUI's own views (the room around the blocks, a block's title) and from the AppKit
/// views in them (a block's text, the prompt, the running program), and says the same in each.
enum MenuEntry {
    case item(_ title: String, symbol: String? = nil, isEnabled: Bool = true, action: @MainActor () -> Void)
    case divider
}

/// The entries as SwiftUI menu items.
struct MenuEntries: View {
    let entries: [MenuEntry]

    var body: some View {
        ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
            switch entry {
            case .item(let title, let symbol, let isEnabled, let action):
                Button(action: action) {
                    if let symbol { Label(title, systemImage: symbol) } else { Text(title) }
                }
                .disabled(!isEnabled)
            case .divider:
                Divider()
            }
        }
    }
}

extension NSMenu {
    /// An AppKit menu item that does what its entry says.
    private final class EntryItem: NSMenuItem {
        private let run: @MainActor () -> Void

        init(title: String, symbol: String?, isEnabled: Bool, run: @escaping @MainActor () -> Void) {
            self.run = run
            super.init(title: title, action: isEnabled ? #selector(chosen) : nil, keyEquivalent: "")
            target = self
            if let symbol { image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        }

        required init(coder: NSCoder) { fatalError("not made from an archive") }

        @MainActor @objc private func chosen() { run() }
    }

    /// Add entries after what the menu holds, with a divider between the two.
    func add(_ entries: [MenuEntry]) {
        guard !entries.isEmpty else { return }
        if !items.isEmpty { addItem(.separator()) }
        autoenablesItems = false
        for entry in entries {
            switch entry {
            case .item(let title, let symbol, let isEnabled, let action):
                let item = EntryItem(title: title, symbol: symbol, isEnabled: isEnabled, run: action)
                item.isEnabled = isEnabled
                addItem(item)
            case .divider:
                addItem(.separator())
            }
        }
    }
}

extension EnvironmentValues {
    /// The right-click menu of the pane a view is part of (splitting it, closing it), as it
    /// is when asked. Nil outside a pane.
    @Entry var paneMenu: (@MainActor () -> [MenuEntry])?
}

extension WindowState {
    /// What a right click anywhere in a pane offers for the pane itself.
    func menu(for pane: PaneModel) -> [MenuEntry] {
        guard let tab = tabs.first(where: { $0.panes.contains(pane) }) else { return [] }
        let isSplit = tab.panes.count > 1
        return [
            .item("Split Right", symbol: "rectangle.righthalf.inset.filled") {
                tab.focus(pane)
                tab.split(.right)
            },
            .item("Split Left", symbol: "rectangle.lefthalf.inset.filled") {
                tab.focus(pane)
                tab.split(.left)
            },
            .item("Split Down", symbol: "rectangle.bottomhalf.inset.filled") {
                tab.focus(pane)
                tab.split(.down)
            },
            .item("Split Up", symbol: "rectangle.tophalf.inset.filled") {
                tab.focus(pane)
                tab.split(.up)
            },
            .divider,
            .item("Show Variables", symbol: "list.bullet.rectangle") {
                tab.focus(pane)
                pane.showingEnvironment = true
            },
            .item("Clear", symbol: "eraser") { pane.clearScreen() },
            .divider,
            .item(isSplit ? "Close Pane" : "Close Tab", symbol: "xmark") { [weak self] in self?.requestClose(pane, of: tab) },
        ]
    }
}

extension PaneModel {
    /// What a block's own menu offers (its button, and a right click on it).
    func menu(for block: CommandBlock) -> [MenuEntry] {
        func copy(_ text: String) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
        let hasOutput = !block.output.isEmpty
        return [
            .item("Copy Command", symbol: "terminal") { copy(block.command) },
            .item("Copy Output", symbol: "doc.on.doc", isEnabled: hasOutput) { copy(block.output.plainText) },
            .item("Copy Command and Output", isEnabled: hasOutput) { copy(block.command + "\n" + block.output.plainText) },
            .divider,
            .item("Find in Output…", symbol: "magnifyingglass", isEnabled: hasOutput) { [weak self] in self?.find(in: block) },
            .item("Show All Output", symbol: "arrow.up.left.and.arrow.down.right", isEnabled: hasOutput) { [weak self] in self?.show(block) },
            .divider,
            .item("Run Again", symbol: "arrow.clockwise", isEnabled: shellState == .prompt) { [weak self] in self?.rerun(block) },
        ]
    }
}
