import Foundation
import os

/// The command histories of the machines, one each, so what was run on one host is never
/// suggested on another. Each is kept in a file of its own in `folder`.
@MainActor
final class CommandHistories {
    static let shared = CommandHistories(folder: standardFolder)

    /// ~/Library/Application Support/Swiftty/History
    static let standardFolder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Swiftty/History", isDirectory: true)

    let folder: URL
    private var byMachine: [String: CommandHistory] = [:]

    init(folder: URL) { self.folder = folder }

    /// The history of a machine, by its id (`HostModel.localId`, or "ssh:" and its destination).
    func of(machine id: String) -> CommandHistory {
        if let history = byMachine[id] { return history }
        let history = CommandHistory(file: file(for: id))
        byMachine[id] = history
        return history
    }

    /// The machine's file: its id, with what a file name can't hold escaped.
    func file(for id: String) -> URL {
        let safe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_.@"))
        let name = id.addingPercentEncoding(withAllowedCharacters: safe) ?? id
        return folder.appendingPathComponent(name + ".json")
    }
}

/// The commands run in Swiftty on one machine, saved to its file after each one.
@MainActor
final class CommandHistory {
    private(set) var entries: [String] = []   // oldest first, unique
    private let file: URL?
    /// The most commands kept; the oldest go first.
    let limit: Int

    /// Writes happen one after another, off the main thread, in the order they were asked for.
    private nonisolated static let writer = DispatchQueue(label: "Swiftty.history", qos: .utility)
    private nonisolated static let log = Logger.swiftty("history")

    /// - Parameters:
    ///   - file: where the history is read from and saved to; nil keeps it in memory.
    ///   - limit: the most commands kept.
    init(file: URL? = nil, limit: Int = 5000) {
        self.file = file
        self.limit = limit
        guard let file else { return }
        do {
            entries = try JSONDecoder().decode([String].self, from: Data(contentsOf: file))
        } catch CocoaError.fileReadNoSuchFile {
            // A machine nothing was run on yet.
        } catch {
            Self.log.error("Couldn't read the history in \(file.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    func add(_ command: String) {
        entries.removeAll { $0 == command }
        entries.append(command)
        if entries.count > limit { entries.removeFirst(entries.count - limit) }
        save()
    }

    private func save() {
        guard let file else { return }
        let entries = entries
        Self.writer.async {
            do {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(entries).write(to: file, options: .atomic)
            } catch {
                Self.log.error("Couldn't save the history to \(file.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Waits for what was asked to be saved to be on disk (for tests).
    nonisolated static func finishSaving() { writer.sync {} }

    /// The newest command that starts with `prefix`.
    func suggestion(for prefix: String) -> String? {
        guard !prefix.isEmpty else { return nil }
        return entries.last { $0.hasPrefix(prefix) && $0 != prefix }
    }

    /// Command names (first words), newest first.
    func recentCommandNames(limit: Int = 500) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for entry in entries.reversed() {
            guard let first = entry.split(whereSeparator: \.isWhitespace).first.map(String.init),
                  seen.insert(first).inserted else { continue }
            out.append(first)
            if out.count >= limit { break }
        }
        return out
    }
}
