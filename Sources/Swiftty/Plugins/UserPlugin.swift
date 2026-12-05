import Foundation

/// A plugin written as a JSON file and dropped into Swiftty's Plugins folder —
/// no rebuilding. It can do what built-in plugins do: probes, pills, completions.
///
///     {
///       "id": "npm",
///       "name": "npm",
///       "probes": { "scripts": "…shell printing one script per line…" },
///       "pills": [ { "symbol": "shippingbox", "text": "npm", "when": "scripts" } ],
///       "commands": [ { "name": "npm", "subcommands": [
///           { "name": "run", "arguments": [ { "probe": "scripts" } ] } ] } ]
///     }
///
/// Probe names are local to the file: "scripts" above is reported as "npm.scripts".
/// PLUGINS.md documents the whole format.
struct UserPlugin: SwifttyPlugin {
    let id: String
    let name: String
    let summary: String
    let symbol: String
    let probes: [ShellProbe]
    let commands: [CommandSpec]
    let pillDefinitions: [Definition.Pill]
    /// The file it was loaded from.
    let file: URL

    struct LoadError: Error, CustomStringConvertible {
        var description: String
    }

    // MARK: File format

    struct Definition: Decodable {
        var id: String
        var name: String?
        var summary: String?
        var symbol: String?
        var probes: [String: String]?
        var pills: [Pill]?
        var commands: [Command]?

        struct Pill: Decodable, Sendable {
            var id: String?
            var symbol: String?
            /// "{probe}" is replaced by that probe's output (its first line), "{$NAME}" by a variable of the tab.
            var text: String
            var tint: String?
            var help: String?
            /// Show the pill only when this probe printed something ("$NAME": when that variable is set).
            var when: String?
        }

        struct Command: Decodable {
            var name: String
            var summary: String?
            var aliases: [String]?
            var subcommands: [Command]?
            var options: [Option]?
            var arguments: [Source]?
            /// What each positional argument is, in order: "name" or { "name", "summary", "optional", "repeats" }.
            var hints: [Hint]?
        }

        struct Option: Decodable {
            var names: [String]
            var summary: String?
            var argument: Source?
            /// What the option's value is, when it takes one.
            var hint: String?
        }

        struct Hint: Decodable {
            var name: String
            var summary: String?
            var optional: Bool?
            var repeats: Bool?
            var symbol: String?

            private enum Keys: String, CodingKey { case name, summary, optional, repeats, symbol }

            init(from decoder: Decoder) throws {
                if let name = try? decoder.singleValueContainer().decode(String.self) {
                    self.name = name
                    return
                }
                let c = try decoder.container(keyedBy: Keys.self)
                name = try c.decode(String.self, forKey: .name)
                summary = try c.decodeIfPresent(String.self, forKey: .summary)
                optional = try c.decodeIfPresent(Bool.self, forKey: .optional)
                repeats = try c.decodeIfPresent(Bool.self, forKey: .repeats)
                symbol = try c.decodeIfPresent(String.self, forKey: .symbol)
            }
        }

        /// "files", "directories", { "values": […] } or { "probe": "name" }.
        enum Source: Decodable {
            case files, directories
            case values([String], symbol: String?)
            case probe(String, symbol: String?)

            private enum Keys: String, CodingKey { case values, probe, symbol }

            init(from decoder: Decoder) throws {
                if let word = try? decoder.singleValueContainer().decode(String.self) {
                    switch word {
                    case "files": self = .files
                    case "directories", "folders": self = .directories
                    default:
                        throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                            debugDescription: "unknown argument source \"\(word)\" (use \"files\", \"directories\", {\"values\": […]} or {\"probe\": \"name\"})"))
                    }
                    return
                }
                let c = try decoder.container(keyedBy: Keys.self)
                let symbol = try c.decodeIfPresent(String.self, forKey: .symbol)
                if let values = try c.decodeIfPresent([String].self, forKey: .values) {
                    self = .values(values, symbol: symbol)
                } else if let probe = try c.decodeIfPresent(String.self, forKey: .probe) {
                    self = .probe(probe, symbol: symbol)
                } else {
                    throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                        debugDescription: "an argument source needs \"values\" or \"probe\""))
                }
            }
        }
    }

    // MARK: Loading

    init(contentsOf file: URL) throws {
        let data = try Data(contentsOf: file)
        try self.init(json: data, file: file)
    }

    init(json: Data, file: URL = URL(fileURLWithPath: "/dev/null")) throws {
        let def: Definition
        do {
            def = try JSONDecoder().decode(Definition.self, from: json)
        } catch let error as DecodingError {
            throw LoadError(description: Self.describe(error))
        }
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-_")
        guard !def.id.isEmpty, def.id.allSatisfy(allowed.contains) else {
            throw LoadError(description: "\"id\" must be lowercase letters, digits, - or _")
        }
        for name in (def.probes ?? [:]).keys where name.isEmpty || !name.allSatisfy(allowed.contains) {
            throw LoadError(description: "probe name \"\(name)\" must be lowercase letters, digits, - or _")
        }
        id = def.id
        name = def.name ?? def.id
        summary = def.summary ?? "Your plugin, from \(file.lastPathComponent)."
        symbol = def.symbol ?? "puzzlepiece.extension"
        self.file = file
        let prefix = def.id + "."
        probes = (def.probes ?? [:]).sorted { $0.key < $1.key }.map { ShellProbe(prefix + $0.key, $0.value) }
        pillDefinitions = def.pills ?? []
        commands = (def.commands ?? []).map { Self.spec($0, prefix: prefix) }
    }

    /// A probe named in the file, as its full key. Names with a dot refer to another plugin's probe.
    private static func key(_ name: String, prefix: String) -> String {
        name.contains(".") ? name : prefix + name
    }

    private static func spec(_ c: Definition.Command, prefix: String) -> CommandSpec {
        CommandSpec(c.name, c.summary, aliases: c.aliases ?? [],
                    subcommands: (c.subcommands ?? []).map { spec($0, prefix: prefix) },
                    options: (c.options ?? []).map { o in
                        CommandSpec.Option(names: o.names, summary: o.summary,
                                           argument: o.argument.map { source($0, prefix: prefix) }, hint: o.hint)
                    },
                    arguments: c.arguments.map { $0.map { source($0, prefix: prefix) } },
                    hints: (c.hints ?? []).map {
                        ArgumentHint($0.name, $0.summary, optional: $0.optional ?? false, repeats: $0.repeats ?? false,
                                     symbol: $0.symbol)
                    })
    }

    private static func source(_ s: Definition.Source, prefix: String) -> ArgumentSource {
        switch s {
        case .files: return .files
        case .directories: return .directories
        case .values(let values, let symbol):
            return .oneOf(values, kind: symbol.map { .symbol($0) } ?? .value)
        case .probe(let name, let symbol):
            let key = key(name, prefix: prefix)
            return .words(kind: symbol.map { .symbol($0) } ?? .value) { $0.lines(key) }
        }
    }

    private static func describe(_ error: DecodingError) -> String {
        func path(_ c: DecodingError.Context) -> String {
            let p = c.codingPath.map { $0.intValue.map { "[\($0)]" } ?? $0.stringValue }.joined(separator: ".")
            return p.isEmpty ? "" : " at \(p)"
        }
        switch error {
        case .keyNotFound(let key, let c): return "missing \"\(key.stringValue)\"\(path(c))"
        case .typeMismatch(_, let c), .valueNotFound(_, let c): return "wrong kind of value\(path(c)): \(c.debugDescription)"
        case .dataCorrupted(let c):
            return c.underlyingError.map { "not valid JSON: \($0.localizedDescription)" } ?? "\(c.debugDescription)\(path(c))"
        @unknown default: return "couldn't be read"
        }
    }

    // MARK: Pills

    func pills(for shell: ShellSnapshot) -> [StatusPill] {
        let prefix = id + "."
        var out: [StatusPill] = []
        for (index, pill) in pillDefinitions.enumerated() {
            if let when = pill.when, Self.value(when, shell: shell, prefix: prefix) == nil { continue }
            guard let text = Self.fill(pill.text, shell: shell, prefix: prefix), !text.isEmpty else { continue }
            out.append(StatusPill(id: prefix + (pill.id ?? "pill\(index)"), symbol: pill.symbol ?? symbol, text: text,
                                  tint: Self.tint(pill.tint), help: pill.help.flatMap { Self.fill($0, shell: shell, prefix: prefix) }))
        }
        return out
    }

    /// What a name in a pill stands for: "$NAME" is one of the tab's variables, anything else
    /// the first line a probe printed. Nil when there is nothing.
    static func value(_ name: String, shell: ShellSnapshot, prefix: String) -> String? {
        if name.hasPrefix("$") {
            guard let value = shell.environment[String(name.dropFirst())], !value.isEmpty else { return nil }
            return value
        }
        return shell.lines(key(name, prefix: prefix)).first
    }

    /// Replace each "{probe}" or "{$VARIABLE}" with its value; nil when one of them is empty.
    static func fill(_ template: String, shell: ShellSnapshot, prefix: String) -> String? {
        var out = ""
        var rest = template[...]
        while let open = rest.firstIndex(of: "{") {
            out += rest[..<open]
            guard let close = rest[open...].firstIndex(of: "}") else { break }
            let name = String(rest[rest.index(after: open)..<close])
            guard let value = value(name, shell: shell, prefix: prefix) else { return nil }
            out += value
            rest = rest[rest.index(after: close)...]
        }
        return out + rest
    }

    static func tint(_ name: String?) -> StatusPill.Tint {
        switch name {
        case "accent": .accent
        case "red": .red
        case "orange": .orange
        case "yellow": .yellow
        case "green": .green
        case "blue": .blue
        case "purple": .purple
        default: .secondary
        }
    }

    // MARK: The folder

    /// ~/Library/Application Support/Swiftty/Plugins
    static var folder: URL {
        #if DEBUG
        // SWIFTTY_PLUGINS_DIR: another folder, for trying things without touching the real one.
        if let dir = ProcessInfo.processInfo.environment["SWIFTTY_PLUGINS_DIR"] { return URL(fileURLWithPath: dir, isDirectory: true) }
        #endif
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Swiftty/Plugins", isDirectory: true)
    }

    /// Every *.json plugin in the folder, and what's wrong with the ones that didn't load.
    static func loadAll(from folder: URL = folder, reserved: Set<String>) -> (plugins: [UserPlugin], problems: [String: String]) {
        let files = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension.lowercased() == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        var plugins: [UserPlugin] = []
        var problems: [String: String] = [:]
        var taken = reserved
        for file in files {
            do {
                let plugin = try UserPlugin(contentsOf: file)
                guard taken.insert(plugin.id).inserted else {
                    throw LoadError(description: "another plugin already uses the id \"\(plugin.id)\"")
                }
                plugins.append(plugin)
            } catch {
                problems[file.lastPathComponent] = String(describing: error)
            }
        }
        return (plugins, problems)
    }

    /// A small working plugin to start from.
    static let example = #"""
    {
      "id": "npm",
      "name": "npm",
      "summary": "Shows when a folder is an npm project and completes its scripts.",
      "symbol": "shippingbox",

      "probes": {
        "name": "[ -f package.json ] && sed -n 's/^ *\"name\": *\"\\([^\"]*\\)\".*/\\1/p' package.json | head -n 1",
        "scripts": "[ -f package.json ] && sed -n '/\"scripts\"/,/}/{/\"scripts\"/!s/^ *\"\\([^\"]*\\)\":.*/\\1/p;}' package.json"
      },

      "pills": [
        { "symbol": "shippingbox", "text": "{name}", "tint": "red", "help": "npm package {name}" }
      ],

      "commands": [
        {
          "name": "npm",
          "summary": "Node package manager",
          "subcommands": [
            { "name": "run", "summary": "Run a script", "arguments": [ { "probe": "scripts", "symbol": "play" } ],
              "hints": [ { "name": "script", "summary": "A script from package.json" } ] },
            { "name": "install", "aliases": ["i"], "summary": "Install dependencies",
              "options": [ { "names": ["-D", "--save-dev"], "summary": "As a dev dependency" } ],
              "arguments": [],
              "hints": [ { "name": "package", "summary": "Leave out to install what package.json lists", "optional": true, "repeats": true } ] },
            { "name": "test", "summary": "Run the tests", "arguments": [] },
            { "name": "init", "summary": "Create package.json",
              "options": [ { "names": ["-y", "--yes"], "summary": "Accept the defaults" } ],
              "arguments": [] }
          ]
        }
      ]
    }
    """#
}
