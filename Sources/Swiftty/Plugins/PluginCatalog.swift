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
        /// The SHA-256 of that file, when the list says: how an installed copy is told from a newer one.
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
                let data = try await Self.fetch("index.json")
                entries = try JSONDecoder().decode(Index.self, from: data).plugins.filter { Self.isSafe($0) }
                state = .loaded
            } catch {
                state = .failed(Self.describe(error))
            }
        }
    }

    /// Where an entry's plugin lives once installed.
    func file(for entry: Entry) -> URL {
        PluginRegistry.folder.appendingPathComponent(entry.id + ".js")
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
                let data = try await Self.fetch(entry.file)
                // Only something Swiftty can load, and only the plugin that was asked for.
                guard let source = String(data: data, encoding: .utf8) else { throw PluginScript.LoadError(description: "the file isn't text") }
                let plugin = try PluginScript(source: source, file: file(for: entry))
                guard plugin.id == entry.id else { throw PluginScript.LoadError(description: "the file is a different plugin (\(plugin.id))") }
                try FileManager.default.createDirectory(at: PluginRegistry.folder, withIntermediateDirectories: true)
                try data.write(to: file(for: entry), options: .atomic)
                PluginRegistry.shared.reload()
            } catch {
                problems[entry.id] = Self.describe(error)
            }
        }
    }

    /// An entry may only name a plain .js file inside the repository's plugins folder.
    nonisolated static func isSafe(_ entry: Entry) -> Bool {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-_")
        return !entry.id.isEmpty && entry.id.allSatisfy(allowed.contains) && entry.file == "plugins/\(entry.id).js"
    }

    private nonisolated static func fetch(_ path: String) async throws -> Data {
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
