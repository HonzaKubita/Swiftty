import Foundation
import Observation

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
    #if DEBUG
    /// The app's plugins. Development builds only: SWIFTTY_PLUGINS_DIR names another
    /// folder for them, for trying things without touching the real one.
    static let shared = PluginRegistry(folder: ProcessInfo.processInfo.environment["SWIFTTY_PLUGINS_DIR"]
        .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? standardFolder)
    #else
    /// The app's plugins.
    static let shared = PluginRegistry(folder: standardFolder)
    #endif
    private static let disabledKey = "disabledPlugins"
    private static let seededKey = "seededPlugins"

    /// The folder the plugins are files in.
    let folder: URL
    /// The installed plugins, in the order their pills show.
    private(set) var plugins: [PluginScript] = []
    /// File name → what is wrong with it: why it didn't load, or couldn't be put there or removed.
    private(set) var problems: [String: String] = [:]
    private(set) var disabled: Set<String> {
        didSet { defaults.set(disabled.sorted(), forKey: Self.disabledKey) }
    }
    /// Completion for the enabled plugins' commands.
    private(set) var engine = CompletionEngine(specs: [])

    private let defaults: UserDefaults
    /// File name → why a plugin the app carries couldn't be put into the folder.
    private let unseeded: [String: String]
    /// What plugins are still doing about something that happened in a tab.
    @ObservationIgnored private var inFlight: [UUID: Task<Void, Never>] = [:]

    /// - Parameters:
    ///   - folder: where the plugins are.
    ///   - carried: the plugins to start with, put into the folder once (see `seed`).
    ///   - defaults: where it is kept which plugins are switched off and which were put there.
    init(folder: URL = standardFolder, carried: URL? = PluginRegistry.carried, defaults: UserDefaults = .standard) {
        self.folder = folder
        self.defaults = defaults
        disabled = Set(defaults.stringArray(forKey: Self.disabledKey) ?? [])
        unseeded = Self.seed(from: carried, into: folder, defaults: defaults)
        reload()
    }

    // MARK: Folders

    /// ~/Library/Application Support/Swiftty/Plugins
    static let standardFolder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Swiftty/Plugins", isDirectory: true)

    /// The folder of the app's plugins (see `shared`).
    static var folder: URL { shared.folder }

    /// The copies of repository plugins the app carries (scripts/bundle.sh puts them there).
    static var carried: URL? { Bundle.main.resourceURL?.appendingPathComponent("plugins") }

    /// Put the plugins the app carries into a Plugins folder, each one once: a plugin the
    /// person removed afterwards stays removed, and one they changed stays theirs.
    /// - Returns: file name → why it couldn't be put there. Such a plugin doesn't count as
    ///   put there: the next launch tries again.
    @discardableResult
    static func seed(from carried: URL?, into folder: URL, defaults: UserDefaults) -> [String: String] {
        // Run outside an app (the tests), nothing is carried.
        guard let carried, FileManager.default.fileExists(atPath: carried.path) else { return [:] }
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(at: carried, includingPropertiesForKeys: nil)
        } catch {
            PluginScript.log.error("The plugins Swiftty carries couldn't be listed: \(error.localizedDescription, privacy: .public)")
            return [:]
        }
        var seeded = Set(defaults.stringArray(forKey: seededKey) ?? [])
        var problems: [String: String] = [:]
        for file in files where file.pathExtension == "js" && !seeded.contains(file.lastPathComponent) {
            let name = file.lastPathComponent
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let target = folder.appendingPathComponent(name)
                // A file of that name that is there already is the person's own, and stays.
                if !FileManager.default.fileExists(atPath: target.path) { try FileManager.default.copyItem(at: file, to: target) }
                seeded.insert(name)
            } catch {
                problems[name] = "comes with Swiftty, but couldn't be put into the Plugins folder: \(error.localizedDescription)"
            }
        }
        defaults.set(seeded.sorted(), forKey: seededKey)
        return problems
    }

    /// Every plugin in a folder, and what's wrong with the files that didn't load.
    static func load(from folder: URL) -> (plugins: [PluginScript], problems: [String: String]) {
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            // No folder yet: no plugins.
            return ([], [:])
        } catch {
            return ([], [folder.lastPathComponent: "the folder couldn't be read: \(error.localizedDescription)"])
        }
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
        // What the plugins were still doing ends with them.
        inFlight.values.forEach { $0.cancel() }
        inFlight = [:]
        plugins.forEach { $0.deactivate() }
        let loaded = Self.load(from: folder)
        plugins = loaded.plugins
        // A carried plugin that couldn't be put into the folder is said for as long as no file of its name is there.
        problems = unseeded.filter { !FileManager.default.fileExists(atPath: folder.appendingPathComponent($0.key).path) }
            .merging(loaded.problems) { _, loading in loading }
        let active = plugins.filter { isEnabled($0) }
        active.forEach { $0.activate() }
        engine = CompletionEngine(specs: active.flatMap(\.commands))
        // Open tabs are new to the plugins that just started.
        for tab in PluginTab.all {
            tab.keepPills(of: active.map(\.id))
            emit(.tabOpened, in: tab)
            emit(.prompt, in: tab)
        }
    }

    var enabled: [PluginScript] { plugins.filter { isEnabled($0) } }

    func isEnabled(_ plugin: PluginScript) -> Bool { !disabled.contains(plugin.id) }

    func setEnabled(_ plugin: PluginScript, _ on: Bool) {
        if on { disabled.remove(plugin.id) } else { disabled.insert(plugin.id) }
        reload()
    }

    /// Take a plugin's file out of the folder. When it can't be, the plugin stays as it is
    /// and `problems` says why.
    func remove(_ plugin: PluginScript) {
        do {
            try FileManager.default.removeItem(at: plugin.file)
            reload()
        } catch {
            problems[plugin.file.lastPathComponent] = "couldn't be removed: \(error.localizedDescription)"
        }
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
    /// waits for them: each answers (sets its pills) when it is done. What they are still
    /// doing when the plugins start afresh (`reload`) is cancelled.
    func emit(_ event: PluginEvent, in tab: PluginTab) {
        for plugin in plugins where plugin.isActive {
            if case .tabClosed = event {} else if !plugin.listens(to: event) { continue }
            let id = UUID()
            inFlight[id] = Task { [weak self] in
                await plugin.dispatch(event, to: tab)
                self?.inFlight[id] = nil
            }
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
