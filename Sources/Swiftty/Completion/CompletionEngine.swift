import Foundation

/// Works out the completion list for a command line.
///
/// The command name completes from the programs on the shell's PATH; its
/// arguments complete from the plugin `CommandSpec` for that command, or as
/// files when no plugin knows it.
struct CompletionEngine: Sendable {
    /// Specs by command name and alias.
    var specs: [String: CommandSpec]
    var executables = ExecutableIndex()

    static let limit = 80

    /// Swiftty's own commands, and the zsh ones people reach for.
    static let builtins = ["alias", "cd", "clear", "eval", "exit", "export", "source", "unalias", "unset"]
    /// Commands that run the command that follows them.
    static let wrappers: Set<String> = ["sudo", "command", "exec", "nohup", "time", "env", "xargs", "builtin", "noglob"]

    init(specs: [CommandSpec]) {
        var byName: [String: CommandSpec] = [:]
        for spec in specs {
            for name in spec.allNames where byName[name] == nil { byName[name] = spec }
        }
        self.specs = byName
    }

    struct Result: Sendable {
        /// The part of the text a completion replaces.
        var range: NSRange
        var items: [Completion]
    }

    /// - Parameter recentCommands: command names from history, newest first; used
    ///   when the shell's PATH can't be listed.
    func completions(text: String, caret: Int, shell: ShellSnapshot, host: ShellHost,
                     recentCommands: [String] = []) async -> Result {
        let line = CommandLine.parse(text, caret: caret)
        let words = Self.strippingWrappers(line.words)
        let current = line.current
        let items: [Completion]

        if words.isEmpty {
            if PathCompleter.looksLikePath(current) {
                items = await PathCompleter.complete(current, shell: shell, host: host, directoriesOnly: false)
            } else if current.isEmpty {
                items = []
            } else {
                items = await commandNames(matching: current, shell: shell, host: host, recent: recentCommands)
            }
        } else if let spec = specs[(words[0] as NSString).lastPathComponent] {
            let request = CompletionRequest(words: words, current: current, shell: shell)
            var found = await Self.complete(spec, request: request, host: host)
            if found.isEmpty, PathCompleter.looksLikePath(current) {
                found = await PathCompleter.complete(current, shell: shell, host: host, directoriesOnly: false)
            }
            items = found
        } else {
            items = await PathCompleter.complete(current, shell: shell, host: host, directoriesOnly: false)
        }

        var seen = Set<String>()
        let unique = items.filter { seen.insert($0.replacement).inserted }
        return Result(range: line.range, items: Array(unique.prefix(Self.limit)))
    }

    /// Drop `sudo`, `env VAR=x` and friends, so the real command is first.
    static func strippingWrappers(_ words: [String]) -> [String] {
        var rest = words[...]
        while let first = rest.first {
            let isAssignment = first.contains("=") && !first.hasPrefix("=") && !first.contains("/")
                && first.prefix(while: { $0 != "=" }).allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
            if isAssignment {
                rest = rest.dropFirst()
            } else if wrappers.contains(first) {
                rest = rest.dropFirst()
                // The wrapper's own options (sudo -u root …) aren't the command.
                while let next = rest.first, next.hasPrefix("-") { rest = rest.dropFirst() }
            } else {
                break
            }
        }
        return Array(rest)
    }

    private func commandNames(matching current: String, shell: ShellSnapshot, host: ShellHost,
                              recent: [String]) async -> [Completion] {
        var detail: [String: String] = [:]
        var names = Set(Self.builtins)
        for (name, spec) in specs {
            names.insert(name)
            if let summary = spec.summary { detail[name] = summary }
        }
        if let path = shell["core.path"] {
            names.formUnion(await executables.names(path: path, host: host))
        } else {
            names.formUnion(recent)
        }
        return names.filter { $0.hasPrefix(current) }
            .sorted { ($0.count, $0) < ($1.count, $1) }
            .map { Completion($0, kind: .command, detail: detail[$0]) }
    }

    // MARK: Specs

    struct Resolved {
        var spec: CommandSpec
        /// The command and subcommand names that led to `spec`, as typed.
        var path: [String]
        /// Set when the word at the caret is the value of this option.
        var option: CommandSpec.Option?
        /// How many positional arguments of `spec` come before the word at the caret.
        var position: Int

        var optionValue: ArgumentSource? { option?.argument }
    }

    /// Walk the words after the command name down the spec's subcommands.
    static func resolve(_ root: CommandSpec, arguments: ArraySlice<String>, command: String? = nil) -> Resolved {
        var spec = root
        var path = [command ?? root.name]
        var pending: CommandSpec.Option?
        var position = 0
        for word in arguments {
            if pending != nil {
                pending = nil
            } else if word.hasPrefix("-"), word != "-" {
                let option = spec.options.first { $0.names.contains(word) }
                pending = option?.takesValue == true ? option : nil
            } else if position == 0, let sub = spec.subcommands.first(where: { $0.allNames.contains(word) }) {
                spec = sub
                path.append(word)
            } else {
                position += 1
            }
        }
        return Resolved(spec: spec, path: path, option: pending, position: position)
    }

    // MARK: Argument hints

    /// What the command expects where the caret is, from the plugins' hints.
    struct ArgumentHelp: Sendable, Equatable {
        struct Part: Sendable, Equatable {
            var text: String
            /// The part the caret is in.
            var isCurrent = false
        }
        /// The command as a signature: "git", "switch", "‹branch›".
        var parts: [Part]
        /// What goes in the current part.
        var summary: String?
        /// The current part's placeholder ("‹branch›"), for showing after the caret.
        var placeholder: String? { parts.first(where: \.isCurrent)?.text }
    }

    /// Nil when no plugin knows the command, or it has nothing to say about this place.
    func argumentHelp(text: String, caret: Int) -> ArgumentHelp? {
        let line = CommandLine.parse(text, caret: caret)
        let words = Self.strippingWrappers(line.words)
        guard let command = words.first, let root = specs[(command as NSString).lastPathComponent] else { return nil }
        let resolved = Self.resolve(root, arguments: words.dropFirst(), command: command)
        let spec = resolved.spec
        var parts = resolved.path.map { ArgumentHelp.Part(text: $0) }

        // The value of an option: "-m ‹message›".
        if let option = resolved.option {
            parts.append(.init(text: words.last ?? option.names[0]))
            parts.append(.init(text: "‹\(option.hint ?? "value")›", isCurrent: true))
            return ArgumentHelp(parts: parts, summary: option.summary)
        }
        // An option being typed: say what it does once it is one the command has.
        if line.current.hasPrefix("-"), line.current != "-" {
            guard let option = spec.options.first(where: { $0.names.contains(line.current) }), let summary = option.summary
            else { return nil }
            parts.append(.init(text: line.current, isCurrent: true))
            if let hint = option.hint { parts.append(.init(text: "‹\(hint)›")) }
            return ArgumentHelp(parts: parts, summary: summary)
        }
        guard !spec.hints.isEmpty else {
            // No hints, but a choice of subcommands still to make.
            guard !spec.subcommands.isEmpty, resolved.position == 0 else { return nil }
            parts.append(.init(text: "‹command›", isCurrent: true))
            return ArgumentHelp(parts: parts, summary: spec.summary)
        }
        var index = resolved.position
        if index >= spec.hints.count {
            guard spec.hints.last?.repeats == true else { return nil }
            index = spec.hints.count - 1
        }
        for (i, hint) in spec.hints.enumerated() {
            var text = "‹\(hint.name)›" + (hint.repeats ? "…" : "")
            if hint.optional { text = "[" + text + "]" }
            parts.append(.init(text: text, isCurrent: i == index))
        }
        return ArgumentHelp(parts: parts, summary: spec.hints[index].summary ?? spec.summary)
    }

    static func complete(_ root: CommandSpec, request: CompletionRequest, host: ShellHost) async -> [Completion] {
        let resolved = resolve(root, arguments: request.words.dropFirst())
        let spec = resolved.spec
        let current = request.current

        if let option = resolved.option {
            // The value of an option: its own source, or nothing when it only has a hint
            // (never the command's arguments, which don't belong there).
            guard let source = option.argument else { return [] }
            return await values(of: source, request: request, host: host)
        }
        if current.hasPrefix("-") {
            return spec.options.flatMap { option in
                option.names.filter { $0.hasPrefix(current) }
                    .map { Completion($0, kind: .option, detail: option.summary) }
            }
        }
        var items = spec.subcommands
            .filter { sub in sub.allNames.contains { $0.hasPrefix(current) } }
            .map { Completion($0.name, kind: .subcommand, detail: $0.summary) }
        let sources = spec.arguments ?? (spec.subcommands.isEmpty ? [.files] : [])
        for source in sources {
            items += await values(of: source, request: request, host: host)
        }
        return items
    }

    private static func values(of source: ArgumentSource, request: CompletionRequest, host: ShellHost) async -> [Completion] {
        switch source.storage {
        case .files(let directoriesOnly):
            return await PathCompleter.complete(request.current, shell: request.shell, host: host,
                                                directoriesOnly: directoriesOnly)
        case .custom(let make):
            return filter(await make(request), by: request.current)
        }
    }

    /// Rows that start with what's typed, then rows that merely contain it.
    static func filter(_ items: [Completion], by current: String) -> [Completion] {
        guard !current.isEmpty else { return items }
        let needle = current.lowercased()
        var starts: [Completion] = [], contains: [Completion] = []
        for item in items {
            let name = item.display.lowercased()
            if name.hasPrefix(needle) {
                starts.append(item)
            } else if needle.count >= 2, name.contains(needle) {
                contains.append(item)
            }
        }
        return starts + contains
    }
}
