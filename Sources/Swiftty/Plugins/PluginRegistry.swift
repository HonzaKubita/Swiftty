import Foundation
import Observation

extension Notification.Name {
    /// The set of enabled plugins changed (one was installed, removed or switched).
    static let pluginsChanged = Notification.Name("SwifttyPluginsChanged")
}

/// The plugins that are installed, which of them are switched on, and telling them what
/// happens in tabs.
///
/// Every plugin is a JavaScript file in the user's Plugins folder, and they are all the
/// same kind of thing: none is built into the app. Their sources live in the
/// swiftty-plugins repository; Swiftty carries a copy of a few (the folder pill, git, …)
/// and puts them into the folder the first time it runs, so a new install has them
/// without a network. From then on they are installed plugins like any other: they can be
/// switched off, removed, or updated from the repository.
@MainActor
@Observable
final class PluginRegistry {
    static let shared = PluginRegistry()
    private static let disabledKey = "disabledPlugins"
    private static let seededKey = "seededPlugins"

    /// The installed plugins, in the order their pills show.
    private(set) var plugins: [PluginScript] = []
    /// File name → why it didn't load.
    private(set) var problems: [String: String] = [:]
    private(set) var disabled: Set<String> {
        didSet { UserDefaults.standard.set(disabled.sorted(), forKey: Self.disabledKey) }
    }
    /// Completion for the enabled plugins' commands.
    private(set) var engine = CompletionEngine(specs: [])

    private init() {
        disabled = Set(UserDefaults.standard.stringArray(forKey: Self.disabledKey) ?? [])
        Self.seed()
        reload()
    }

    // MARK: Folders

    /// ~/Library/Application Support/Swiftty/Plugins
    static var folder: URL {
        #if DEBUG
        // SWIFTTY_PLUGINS_DIR: another folder, for trying things without touching the real one.
        if let dir = ProcessInfo.processInfo.environment["SWIFTTY_PLUGINS_DIR"] { return URL(fileURLWithPath: dir, isDirectory: true) }
        #endif
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Swiftty/Plugins", isDirectory: true)
    }

    /// The copies of repository plugins the app carries (scripts/bundle.sh puts them there).
    static var carried: URL? { Bundle.main.resourceURL?.appendingPathComponent("plugins") }

    /// Put the plugins the app carries into the Plugins folder, each one once: a plugin the
    /// person removed afterwards stays removed, and one they changed stays theirs.
    static func seed(from carried: URL? = carried, into folder: URL = folder, defaults: UserDefaults = .standard) {
        guard let carried, let files = try? FileManager.default.contentsOfDirectory(at: carried, includingPropertiesForKeys: nil) else { return }
        var seeded = Set(defaults.stringArray(forKey: seededKey) ?? [])
        for file in files where file.pathExtension == "js" && !seeded.contains(file.lastPathComponent) {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let target = folder.appendingPathComponent(file.lastPathComponent)
            if !FileManager.default.fileExists(atPath: target.path) { try? FileManager.default.copyItem(at: file, to: target) }
            seeded.insert(file.lastPathComponent)
        }
        defaults.set(seeded.sorted(), forKey: seededKey)
    }

    /// Every plugin in a folder, and what's wrong with the files that didn't load.
    static func load(from folder: URL) -> (plugins: [PluginScript], problems: [String: String]) {
        let files = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        var plugins: [PluginScript] = []
        var problems: [String: String] = [:]
        var taken = Set<String>()
        for file in files {
            switch file.pathExtension.lowercased() {
            case "js":
                do {
                    let plugin = try PluginScript(contentsOf: file)
                    guard taken.insert(plugin.id).inserted else {
                        throw PluginScript.LoadError(description: "another plugin already uses the id \"\(plugin.id)\"")
                    }
                    plugins.append(plugin)
                } catch {
                    problems[file.lastPathComponent] = String(describing: error)
                }
            case "json":
                problems[file.lastPathComponent] = "written for an older Swiftty: plugins are JavaScript files now (see PLUGINS.md)"
            default:
                break
            }
        }
        // The order pills show in: what each plugin asks for, then by name.
        plugins.sort { ($0.order, $0.name.lowercased()) < ($1.order, $1.name.lowercased()) }
        return (plugins, problems)
    }

    /// Read the Plugins folder again. Every plugin starts afresh.
    func reload() {
        plugins.forEach { $0.deactivate() }
        let loaded = Self.load(from: Self.folder)
        plugins = loaded.plugins
        problems = loaded.problems
        let active = plugins.filter { isEnabled($0) }
        active.forEach { $0.activate() }
        engine = CompletionEngine(specs: active.flatMap(\.commands))
        // Open tabs are new to the plugins that just started.
        for tab in PluginTab.all {
            tab.keepPills(of: active.map(\.id))
            emit(.tabOpened, in: tab)
            emit(.prompt, in: tab)
        }
        NotificationCenter.default.post(name: .pluginsChanged, object: nil)
    }

    var enabled: [PluginScript] { plugins.filter { isEnabled($0) } }

    func isEnabled(_ plugin: PluginScript) -> Bool { !disabled.contains(plugin.id) }

    func setEnabled(_ plugin: PluginScript, _ on: Bool) {
        if on { disabled.remove(plugin.id) } else { disabled.insert(plugin.id) }
        reload()
    }

    /// Take a plugin's file out of the folder.
    func remove(_ plugin: PluginScript) {
        try? FileManager.default.removeItem(at: plugin.file)
        reload()
    }

    // MARK: Events

    /// A tab opened: plugins hear of it and can show their pills in it.
    func opened(_ tab: PluginTab) {
        tab.open()
        tab.keepPills(of: enabled.map(\.id))
        emit(.tabOpened, in: tab)
    }

    func closed(_ tab: PluginTab) {
        emit(.tabClosed, in: tab)
        tab.close()
    }

    /// Tell the plugins that listen for it of something that happened in a tab. Nothing
    /// waits for them: each answers (sets its pills) when it is done.
    func emit(_ event: PluginEvent, in tab: PluginTab) {
        for plugin in plugins where plugin.isActive {
            if case .tabClosed = event {} else if !plugin.listens(to: event) { continue }
            Task { @MainActor in await plugin.dispatch(event, to: tab) }
        }
    }

    /// A small working plugin to start from.
    static let example = #"""
    // An example plugin: shows when a folder is an npm project and completes its scripts.
    // PLUGINS.md in Swiftty's repository documents everything a plugin can do.
    swiftty.plugin({
      id: "example",
      name: "Example",
      summary: "Shows when a folder is an npm project and completes its scripts.",
      symbol: "shippingbox",

      // Called once, when the plugin is switched on. Subscribe to what you want to hear of.
      activate() {
        // "prompt": the tab waits for a command again (it opened, or a command ended).
        swiftty.on("prompt", async tab => {
          const text = await tab.read("package.json");
          let project = null;
          try { project = text && JSON.parse(text); } catch {}
          // The tab object is the same one every time: keep what you learned on it.
          tab.scripts = (project && project.scripts) || {};
          tab.setPills(project ? [{ symbol: "shippingbox", text: project.name || "npm", tint: "red" }] : []);
        });
      },

      commands: [{
        name: "npm", summary: "Node package manager",
        subcommands: [
          { name: "run", summary: "Run a script",
            arguments: [{ symbol: "play", values: ({ tab }) =>
              Object.entries(tab.scripts || {}).map(([text, detail]) => ({ text, detail })) }],
            hints: [{ name: "script", summary: "A script from package.json" }] },
          { name: "install", aliases: ["i"], summary: "Install dependencies",
            options: [{ names: ["-D", "--save-dev"], summary: "As a dev dependency" }],
            arguments: [],
            hints: [{ name: "package", summary: "Leave out to install what package.json lists", optional: true, repeats: true }] },
          { name: "test", summary: "Run the tests", arguments: [] },
        ],
      }],
    });
    """#
}
