import Foundation

// The plugin API. A plugin teaches Swiftty about one program or tool:
//
//   • `commands` — completions and argument hints for its command line, as a declarative spec
//   • `probes`   — small shell snippets that report state after every command
//   • `pills`    — status pills above the prompt, built from that state
//
// Plugins are plain value types with no access to the UI or to the shell's terminal. Everything
// they know about the shell comes from `ShellSnapshot`, so the same plugin
// works for tabs on this Mac and on servers running Swiftty's backend.
//
// Users can also add plugins without rebuilding, as JSON files (see UserPlugin.swift).
//
// To add a built-in one: create a file in Plugins/Builtin, conform to `SwifttyPlugin`,
// and add it to `PluginRegistry.builtins`. GitPlugin.swift is a good one to copy.

protocol SwifttyPlugin: Sendable {
    /// Stable identifier, also the prefix of its probe keys ("git" → "git.branch").
    var id: String { get }
    /// Shown in Settings › Plugins.
    var name: String { get }
    var summary: String { get }
    /// SF Symbol shown in Settings.
    var symbol: String { get }

    /// Shell snippets run after every command, on the machine the tab is on.
    var probes: [ShellProbe] { get }
    /// Completion specs for the commands this plugin knows.
    var commands: [CommandSpec] { get }
    /// Pills to show above the prompt for a shell in this state, in order.
    func pills(for shell: ShellSnapshot) -> [StatusPill]
}

extension SwifttyPlugin {
    var symbol: String { "puzzlepiece.extension" }
    var probes: [ShellProbe] { [] }
    var commands: [CommandSpec] { [] }
    func pills(for shell: ShellSnapshot) -> [StatusPill] { [] }
}

// MARK: - Shell state

/// A shell snippet whose standard output Swiftty reads after every command.
///
/// The backend runs all probes in one `/bin/sh`, in the tab's folder and with its
/// (exported) variables. Rules:
///   • POSIX sh syntax only.
///   • It should be fast (a few milliseconds): the pills are stale until it finishes.
///   • It can't change the tab's state; it runs in its own sh.
///   • Print nothing when there is nothing to report. stderr is discarded.
struct ShellProbe: Sendable, Hashable {
    /// "<plugin id>.<name>", e.g. "git.branch". Read it back with `shell["git.branch"]`.
    var key: String
    var script: String

    init(_ key: String, _ script: String) {
        self.key = key
        self.script = script
    }
}

/// What Swiftty knows about a shell at its current prompt.
struct ShellSnapshot: Sendable, Equatable {
    /// The shell's working directory (absolute path on its machine).
    var cwd = ""
    /// The user's home directory on the shell's machine, when known.
    var home: String?
    /// False when the tab is on another machine (its backend runs there, over ssh).
    var isLocal = true
    /// Exit code of the last finished command.
    var lastExitCode: Int32?
    /// The tab's variables (what programs started in it get as their environment).
    var environment: [String: String] = [:]
    /// Probe output by key, trimmed.
    var values: [String: String] = [:]

    /// The folders programs are looked for in.
    var path: String? { environment["PATH"] }

    /// A probe's output, or nil when it printed nothing.
    subscript(key: String) -> String? {
        guard let v = values[key], !v.isEmpty else { return nil }
        return v
    }

    /// A probe's output split into non-empty lines.
    func lines(_ key: String) -> [String] {
        (values[key] ?? "").split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// `path` with the home directory shortened to "~".
    func abbreviated(_ path: String) -> String {
        guard let home, !home.isEmpty, home != "/" else { return path }
        if path == home { return "~" }
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    /// `path` with a leading "~" replaced by the home directory, made absolute against `cwd`.
    func resolved(_ path: String) -> String {
        if path == "~" || path.hasPrefix("~/") {
            guard let home else { return path }
            return home + path.dropFirst(1)
        }
        if path.hasPrefix("/") { return path }
        if path.isEmpty { return cwd }
        return cwd.hasSuffix("/") ? cwd + path : cwd + "/" + path
    }
}

// MARK: - Status pills

/// A small labelled capsule above the prompt (the folder, the git branch, …).
struct StatusPill: Sendable, Hashable, Identifiable {
    enum Tint: Sendable, Hashable {
        case secondary, accent, red, orange, yellow, green, blue, purple
    }

    /// Unique among all pills, e.g. "git.branch".
    var id: String
    /// SF Symbol name.
    var symbol: String
    var text: String
    var tint: Tint = .secondary
    /// Tooltip.
    var help: String?
}

// MARK: - Completions

/// One row in the completion list.
struct Completion: Sendable, Hashable {
    enum Kind: Sendable, Hashable {
        case command, subcommand, option, file, folder, branch, environment, value
        /// Any SF Symbol.
        case symbol(String)

        var symbol: String {
            switch self {
            case .command: "terminal"
            case .subcommand: "chevron.forward.square"
            case .option: "minus.square"
            case .file: "doc"
            case .folder: "folder"
            case .branch: "arrow.triangle.branch"
            case .environment: "shippingbox"
            case .value: "textformat.abc"
            case .symbol(let name): name
            }
        }
    }

    /// What the list shows.
    var display: String
    /// The text that replaces the word being completed (already shell-escaped).
    var replacement: String
    var kind: Kind
    /// Dimmed text on the right: a short description.
    var detail: String?

    init(display: String, replacement: String, kind: Kind, detail: String? = nil) {
        self.display = display
        self.replacement = replacement
        self.kind = kind
        self.detail = detail
    }

    /// A plain word: inserted shell-escaped and followed by a space.
    init(_ word: String, kind: Kind = .value, detail: String? = nil) {
        self.init(display: word, replacement: ShellWords.escape(word) + " ", kind: kind, detail: detail)
    }
}

/// What a dynamic completion source is asked.
struct CompletionRequest: Sendable {
    /// The command and the words after it, up to the one being completed (unescaped).
    var words: [String]
    /// The partial word at the caret (unescaped). Results are filtered by it for you.
    var current: String
    var shell: ShellSnapshot
}

/// Where the values of an argument come from.
struct ArgumentSource: Sendable {
    enum Storage: Sendable {
        case files(directoriesOnly: Bool)
        case custom(@Sendable (CompletionRequest) async -> [Completion])
    }
    var storage: Storage

    /// Files and folders.
    static let files = ArgumentSource(storage: .files(directoriesOnly: false))
    /// Folders only.
    static let directories = ArgumentSource(storage: .files(directoriesOnly: true))

    /// A fixed list of words.
    static func oneOf(_ words: [String], kind: Completion.Kind = .value) -> ArgumentSource {
        ArgumentSource(storage: .custom { _ in words.map { Completion($0, kind: kind) } })
    }

    /// Words worked out from the shell's state. Return everything; Swiftty filters by what's typed.
    static func words(kind: Completion.Kind = .value,
                      _ words: @escaping @Sendable (ShellSnapshot) -> [String]) -> ArgumentSource {
        ArgumentSource(storage: .custom { request in words(request.shell).map { Completion($0, kind: kind) } })
    }

    /// Full control over the rows.
    static func custom(_ make: @escaping @Sendable (CompletionRequest) async -> [Completion]) -> ArgumentSource {
        ArgumentSource(storage: .custom(make))
    }
}

/// What a command expects in one place: shown under the prompt while that argument is typed,
/// the way an editor shows a function's parameters.
///
///     ArgumentHint("branch", "The branch to switch to")
///     ArgumentHint("folder", "Where to put it", optional: true)
///     ArgumentHint("file", "What to stage", repeats: true)
struct ArgumentHint: Sendable, Hashable {
    /// A word or two, lowercase: "branch", "commit message".
    var name: String
    /// One short sentence about what goes there.
    var summary: String?
    /// The argument can be left out.
    var optional: Bool
    /// The argument takes any number of values.
    var repeats: Bool
    /// An SF Symbol for the argument's chip. Left out, Swiftty picks one from the name
    /// ("branch", "folder", "url" and other common ones have their own).
    var symbol: String?

    init(_ name: String, _ summary: String? = nil, optional: Bool = false, repeats: Bool = false, symbol: String? = nil) {
        self.name = name
        self.summary = summary
        self.optional = optional
        self.repeats = repeats
        self.symbol = symbol
    }

    /// The symbol to show: the one given, or one that fits the name.
    var icon: String { symbol ?? Self.icon(forName: name) }

    /// A symbol for what an argument is called.
    static func icon(forName name: String) -> String {
        let name = name.lowercased()
        let table: [(words: [String], symbol: String)] = [
            (["url", "link", "address"], "link"),
            (["folder", "directory", "dir", "path", "context"], "folder"),
            (["file", "makefile", "dockerfile", "from", "to", "input", "output"], "doc"),
            (["branch", "base", "start", "upstream"], "arrow.triangle.branch"),
            (["commit", "revision", "ref"], "smallcircle.filled.circle"),
            (["remote", "host", "server"], "network"),
            (["message", "text", "filter"], "text.bubble"),
            (["environment", "env"], "shippingbox"),
            (["package", "crate", "formula", "module"], "shippingbox"),
            (["image"], "cube"),
            (["container", "service"], "cube.box"),
            (["command", "script", "target", "argument"], "terminal"),
            (["count", "jobs", "lines", "number", "port"], "number"),
            (["name", "tag", "user"], "tag"),
            (["="], "equal.circle"),
        ]
        for (words, symbol) in table where words.contains(where: { name.contains($0) }) { return symbol }
        return "character.cursor.ibeam"
    }
}

/// How a command's arguments complete and what they are: its subcommands, options,
/// argument values and hints.
///
///     CommandSpec("conda", "Package and environment manager", subcommands: [
///         CommandSpec("activate", "Activate an environment",
///                     arguments: [.words(kind: .environment) { envs($0) }],
///                     hints: [ArgumentHint("environment", "The environment to activate")]),
///         CommandSpec("deactivate", "Leave the environment", arguments: []),
///     ])
struct CommandSpec: Sendable {
    struct Option: Sendable {
        /// Every spelling, e.g. ["-n", "--name"].
        var names: [String]
        var summary: String?
        /// Set when the option takes a value, to complete it.
        var argument: ArgumentSource?
        /// What the option's value is ("name"), for an option that takes one. Shown while it is typed.
        var hint: String?

        init(_ names: String..., summary: String? = nil, argument: ArgumentSource? = nil, hint: String? = nil) {
            self.init(names: names, summary: summary, argument: argument, hint: hint)
        }

        init(names: [String], summary: String? = nil, argument: ArgumentSource? = nil, hint: String? = nil) {
            self.names = names
            self.summary = summary
            self.argument = argument
            self.hint = hint
        }

        /// True when the word after the option belongs to it.
        var takesValue: Bool { argument != nil || hint != nil }
    }

    var name: String
    var aliases: [String]
    var summary: String?
    var subcommands: [CommandSpec]
    var options: [Option]
    /// Sources for positional arguments, merged in order.
    /// nil means "not specified": files, like the shell's default. `[]` means none.
    var arguments: [ArgumentSource]?
    /// What each positional argument is, in order. Unlike `arguments` (where values come
    /// from), these say what to type: they don't change what completes.
    var hints: [ArgumentHint]

    init(_ name: String, _ summary: String? = nil, aliases: [String] = [],
         subcommands: [CommandSpec] = [], options: [Option] = [], arguments: [ArgumentSource]? = nil,
         hints: [ArgumentHint] = []) {
        self.name = name
        self.aliases = aliases
        self.summary = summary
        self.subcommands = subcommands
        self.options = options
        self.arguments = arguments
        self.hints = hints
    }

    var allNames: [String] { [name] + aliases }
}
