import Foundation
import Observation

extension Notification.Name {
    /// The set of enabled plugins changed (one was installed, removed or switched).
    static let pluginsChanged = Notification.Name("SwifttyPluginsChanged")
}

/// Swiftty's plugins — the built-in ones and the user's own — and which are switched on.
@MainActor
@Observable
final class PluginRegistry {
    /// The plugins compiled into Swiftty, in the order their pills appear. Add yours here.
    nonisolated static let builtins: [any SwifttyPlugin] = [
        CorePlugin(),
        GitPlugin(),
        CondaPlugin(),
    ]

    static let shared = PluginRegistry()
    private static let defaultsKey = "disabledPlugins"

    /// JSON plugins from the user's Plugins folder.
    private(set) var user: [UserPlugin] = []
    /// File name → why it didn't load.
    private(set) var problems: [String: String] = [:]
    private(set) var disabled: Set<String> {
        didSet { UserDefaults.standard.set(disabled.sorted(), forKey: Self.defaultsKey) }
    }
    /// Completion for the enabled plugins' commands.
    private(set) var engine = CompletionEngine(specs: [])

    private init() {
        disabled = Set(UserDefaults.standard.stringArray(forKey: Self.defaultsKey) ?? [])
        reload()
    }

    /// Read the Plugins folder again.
    func reload() {
        let loaded = UserPlugin.loadAll(reserved: Set(Self.builtins.map(\.id)))
        user = loaded.plugins
        problems = loaded.problems
        rebuild()
    }

    private func rebuild() {
        // Built-ins first, so a user plugin can't take over "git" or "cd".
        engine = CompletionEngine(specs: enabled.flatMap(\.commands))
        // Open tabs run the new set of probes, so a plugin's pills and values appear at once.
        NotificationCenter.default.post(name: .pluginsChanged, object: nil)
    }

    var all: [any SwifttyPlugin] { Self.builtins + user }
    var enabled: [any SwifttyPlugin] { all.filter { isEnabled($0) } }

    func isEnabled(_ plugin: any SwifttyPlugin) -> Bool {
        plugin.id == CorePlugin.id || !disabled.contains(plugin.id)
    }

    func setEnabled(_ plugin: any SwifttyPlugin, _ on: Bool) {
        guard plugin.id != CorePlugin.id else { return }
        if on { disabled.remove(plugin.id) } else { disabled.insert(plugin.id) }
        rebuild()
    }

    /// What new shells report before each prompt.
    var probes: [ShellProbe] { enabled.flatMap(\.probes) }

    func pills(for shell: ShellSnapshot) -> [StatusPill] {
        var seen = Set<String>()
        return enabled.flatMap { $0.pills(for: shell) }.filter { seen.insert($0.id).inserted }
    }
}
