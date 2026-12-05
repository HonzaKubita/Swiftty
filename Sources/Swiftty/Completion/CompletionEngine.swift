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
    func completions(text: String, caret: Int, shell: ShellSnapshot, host: HostFiles,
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

    private func commandNames(matching current: String, shell: ShellSnapshot, host: HostFiles,
                              recent: [String]) async -> [Completion] {
        var detail: [String: String] = [:]
        var names = Set(Self.builtins)
        for (name, spec) in specs {
            names.insert(name)
            if let summary = spec.summary { detail[name] = summary }
        }
        if let path = shell.path {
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
        /// The positional arguments of `spec` typed before the word at the caret.
        var positionals: [String]
        /// The options of `spec` typed before the caret, with the value of those that take one.
        var options: [(name: String, hint: String?, value: String?)] = []

        var optionValue: ArgumentSource? { option?.argument }
        var position: Int { positionals.count }
    }

    /// Walk the words after the command name down the spec's subcommands.
    static func resolve(_ root: CommandSpec, arguments: ArraySlice<String>, command: String? = nil) -> Resolved {
        var spec = root
        var path = [command ?? root.name]
        var pending: CommandSpec.Option?
        var positionals: [String] = []
        var options: [(name: String, hint: String?, value: String?)] = []
        for word in arguments {
            if pending != nil {
                options[options.count - 1].value = word
                pending = nil
            } else if word.hasPrefix("-"), word != "-" {
                let option = spec.options.first { $0.names.contains(word) }
                pending = option?.takesValue == true ? option : nil
                options.append((word, option?.hint, nil))
            } else if positionals.isEmpty, let sub = spec.subcommands.first(where: { $0.allNames.contains(word) }) {
                spec = sub
                path.append(word)
                // A subcommand's options are its own.
                options = []
            } else {
                positionals.append(word)
            }
        }
        // The option the caret is in is shown as the current slot, not as one already given.
        if pending != nil { options.removeLast() }
        return Resolved(spec: spec, path: path, option: pending, positionals: positionals, options: options)
    }

    // MARK: Argument hints

    /// What the command expects, from the plugins' hints: the command as a row of slots,
    /// one per argument, with what has been typed into each and which one the caret is in.
    struct ArgumentHelp: Sendable, Equatable {
        struct Slot: Sendable, Equatable {
            enum State: Sendable, Equatable {
                case filled     // typed already
                case current    // the caret is here
                case upcoming   // still to come
            }
            /// What the argument is: "branch". Empty for an option that takes no value.
            var name: String
            var state: State
            /// What was typed into it so far (several for an argument that repeats).
            var values: [String] = []
            var optional = false
            var repeats = false
            /// SF Symbol for its chip.
            var symbol = "character.cursor.ibeam"
            /// Set for an option's slot: the option as typed ("-m").
            var option: String?

            /// The slot as plain text: "‹branch›", "[‹folder›]", "‹file›…".
            var placeholder: String {
                guard !name.isEmpty else { return option ?? "" }
                let text = "‹\(name)›" + (repeats ? "…" : "")
                return optional ? "[" + text + "]" : text
            }
        }

        /// The command and subcommands typed so far: ["git", "switch"].
        var command: [String]
        var slots: [Slot]
        /// What goes in the current slot.
        var summary: String?

        var current: Slot? { slots.first { $0.state == .current } }
        /// The current slot's placeholder ("‹branch›"), for showing after the caret.
        var placeholder: String? { current.flatMap { $0.name.isEmpty ? nil : $0.placeholder } }
        /// The whole thing as one line of text.
        var signature: String {
            (command + slots.flatMap { slot in
                [slot.option, slot.name.isEmpty ? nil : slot.placeholder].compactMap { $0 }
            }).joined(separator: " ")
        }
    }

    /// Nil when no plugin knows the command, or it has nothing to say about it.
    func argumentHelp(text: String, caret: Int) -> ArgumentHelp? {
        let line = CommandLine.parse(text, caret: caret)
        let words = Self.strippingWrappers(line.words)
        guard let command = words.first, let root = specs[(command as NSString).lastPathComponent] else { return nil }
        let resolved = Self.resolve(root, arguments: words.dropFirst(), command: command)
        let spec = resolved.spec
        typealias Slot = ArgumentHelp.Slot

        // The option the caret is in: its value ("-m ‹message›"), or the option itself once
        // it is one the command has.
        var optionSlot: Slot?
        var summary: String?
        if let option = resolved.option {
            let name = option.hint ?? "value"
            optionSlot = Slot(name: name, state: .current, symbol: ArgumentHint.icon(forName: name),
                              option: words.last ?? option.names[0])
            summary = option.summary
        } else if line.current.hasPrefix("-"), line.current != "-" {
            guard let option = spec.options.first(where: { $0.names.contains(line.current) }), option.summary != nil
            else { return nil }
            optionSlot = Slot(name: "", state: .current, symbol: "minus.square", option: line.current)
            summary = option.summary
        }

        // The positional arguments, each with what was typed into it.
        var slots: [Slot] = []
        let typed = resolved.positionals
        for (i, hint) in spec.hints.enumerated() {
            let isLast = i == spec.hints.count - 1
            var slot = Slot(name: hint.name, state: .upcoming, optional: hint.optional, repeats: hint.repeats, symbol: hint.icon)
            if isLast, hint.repeats {
                slot.values = Array(typed.dropFirst(i))
                slot.state = typed.count >= i ? .current : .upcoming
            } else if i < typed.count {
                slot.values = [typed[i]]
                slot.state = .filled
            } else if i == typed.count {
                slot.state = .current
            }
            slots.append(slot)
        }
        if spec.hints.isEmpty {
            // No hints, but maybe a choice of subcommands still to make.
            if !spec.subcommands.isEmpty, typed.isEmpty {
                slots.append(Slot(name: "command", state: .current, symbol: "chevron.forward.square"))
                if optionSlot == nil { summary = spec.summary }
            } else if optionSlot == nil {
                return nil
            }
        } else if optionSlot == nil, let index = slots.firstIndex(where: { $0.state == .current }) {
            summary = spec.hints[index].summary ?? spec.summary
        }
        if let optionSlot {
            // While an option is being typed, the arguments wait.
            for i in slots.indices where slots[i].state == .current { slots[i].state = .upcoming }
            slots.insert(optionSlot, at: slots.firstIndex { $0.state == .upcoming } ?? slots.count)
        }
        // Options already given come first, each with its value.
        let given = resolved.options.map { option in
            Slot(name: option.value == nil ? "" : (option.hint ?? "value"), state: .filled,
                 values: option.value.map { [$0] } ?? [], symbol: "minus.square", option: option.name)
        }
        return ArgumentHelp(command: resolved.path, slots: given + slots, summary: summary)
    }

    static func complete(_ root: CommandSpec, request: CompletionRequest, host: HostFiles) async -> [Completion] {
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

    private static func values(of source: ArgumentSource, request: CompletionRequest, host: HostFiles) async -> [Completion] {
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
