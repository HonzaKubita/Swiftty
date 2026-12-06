import Foundation
import Observation

/// The plugins in Swiftty's plugin repository on GitHub, and installing one from there:
/// its file is downloaded into the user's Plugins folder, where it is a plugin like
/// any other they put there themselves.
@MainActor
@Observable
final class PluginCatalog {
    static let shared = PluginCatalog()

    /// The repository people browse and contribute to.
    static let repository = URL(string: "https://github.com/HonzaKubita/swiftty-plugins")!
    /// Where its files are read from.
    nonisolated static let base = URL(string: "https://raw.githubusercontent.com/HonzaKubita/swiftty-plugins/main/")!

    struct Entry: Decodable, Identifiable, Sendable, Equatable {
        var id: String
        var name: String
        var summary: String
        var symbol: String?
        /// The plugin's file, relative to the repository.
        var file: String
        /// The SHA-256 of that file, when the list says: how an installed copy is told from a
        /// newer one, and a download from the file that was listed.
        var sha256: String?
    }

    private struct Index: Decodable {
        var version: Int
        var plugins: [Entry]
    }

    enum State: Equatable {
        case idle, loading, loaded
        case failed(String)
    }

    /// Where installed plugins live.
    private let folder: URL
    /// Reads a file of the repository, by its path there.
    private let fetch: @Sendable (String) async throws -> Data

    /// - Parameters:
    ///   - folder: the Plugins folder that plugins are installed into.
    ///   - fetch: reads a file of the repository, by its path there.
    init(folder: URL = PluginRegistry.folder, fetch: @escaping @Sendable (String) async throws -> Data = PluginCatalog.fetch) {
        self.folder = folder
        self.fetch = fetch
    }

    private(set) var entries: [Entry] = []
    private(set) var state: State = .idle
    /// Ids being downloaded right now.
    private(set) var installing: Set<String> = []
    /// Id → what went wrong installing it.
    private(set) var problems: [String: String] = [:]

    /// Read the list again. Nothing is sent but the request for the list itself.
    func refresh() {
        guard state != .loading else { return }
        state = .loading
        Task {
            do {
                entries = try await list()
                state = .loaded
            } catch {
                state = .failed(Self.describe(error))
            }
        }
    }

    /// The repository's list as it is now.
    private func list() async throws -> [Entry] {
        try JSONDecoder().decode(Index.self, from: try await fetch("index.json")).plugins.filter { Self.isSafe($0) }
    }

    /// Where an entry's plugin lives once installed.
    func file(for entry: Entry) -> URL {
        folder.appendingPathComponent(entry.id + ".js")
    }

    func isInstalled(_ entry: Entry) -> Bool {
        FileManager.default.fileExists(atPath: file(for: entry).path)
    }

    /// What the repository says of an installed plugin, when it has it.
    func entry(for plugin: PluginScript) -> Entry? {
        entries.first { $0.id == plugin.id && file(for: $0).standardizedFileURL == plugin.file.standardizedFileURL }
    }

    /// True when the repository's file is not the one that is installed.
    func hasUpdate(for plugin: PluginScript) -> Bool {
        guard let listed = entry(for: plugin)?.sha256 else { return false }
        return listed.lowercased() != plugin.digest
    }

    /// Download a plugin and put it in the Plugins folder (over the copy that is there, to update it).
    func install(_ entry: Entry) {
        guard !installing.contains(entry.id) else { return }
        installing.insert(entry.id)
        problems[entry.id] = nil
        Task {
            defer { installing.remove(entry.id) }
            do {
                let data = try await download(entry)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try data.write(to: file(for: entry), options: .atomic)
                PluginRegistry.shared.reload()
            } catch {
                problems[entry.id] = Self.describe(error)
            }
        }
    }

    /// A plugin's file as the repository has it now, checked against the list (see `check`).
    /// The list was read some time ago, and the repository may have changed since: when
    /// the file isn't the one listed, the list is read again, once, and the file held to that.
    func download(_ entry: Entry) async throws -> Data {
        let data = try await fetch(entry.file)
        var listed = entry
        if !Self.isListed(data, in: entry) {
            entries = try await list()
            state = .loaded
            guard let now = entries.first(where: { $0.id == entry.id }) else {
                throw PluginScript.LoadError(description: "the repository doesn't list this plugin any more")
            }
            listed = now
        }
        try Self.check(data, is: listed, at: file(for: listed))
        return data
    }

    /// True when a file is the one an entry lists, as far as the entry says (by its SHA-256).
    nonisolated static func isListed(_ data: Data, in entry: Entry) -> Bool {
        guard let listed = entry.sha256 else { return true }
        return listed.lowercased() == PluginScript.digest(of: data)
    }

    /// Only what the list promised is installed: the very file it lists (when it gives the
    /// file's SHA-256), something Swiftty can load, and the plugin that was asked for.
    /// - Parameter file: where the plugin will live.
    static func check(_ data: Data, is entry: Entry, at file: URL) throws {
        guard isListed(data, in: entry) else {
            throw PluginScript.LoadError(description: "the repository's list is out of date: the file there isn't the one it lists (its SHA-256 differs). Try again in a little while.")
        }
        guard let source = String(data: data, encoding: .utf8) else { throw PluginScript.LoadError(description: "the file isn't text") }
        let plugin = try PluginScript(source: source, file: file)
        guard plugin.id == entry.id else { throw PluginScript.LoadError(description: "the file is a different plugin (\(plugin.id))") }
    }

    /// An entry may only name a plain .js file inside the repository's plugins folder.
    nonisolated static func isSafe(_ entry: Entry) -> Bool {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-_")
        return !entry.id.isEmpty && entry.id.allSatisfy(allowed.contains) && entry.file == "plugins/\(entry.id).js"
    }

    /// A file of the repository on GitHub.
    nonisolated static func fetch(_ path: String) async throws -> Data {
        var request = URLRequest(url: base.appendingPathComponent(path), cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("Swiftty", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw PluginScript.LoadError(description: "the repository answered \((response as? HTTPURLResponse)?.statusCode ?? 0)")
        }
        guard data.count < 1 << 20 else { throw PluginScript.LoadError(description: "the file is too large to be a plugin") }
        return data
    }

    private nonisolated static func describe(_ error: Error) -> String {
        (error as? PluginScript.LoadError)?.description ?? error.localizedDescription
    }
}
