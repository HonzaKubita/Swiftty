import Foundation

/// What a tab's shell knows: Swiftty holds this itself, there is no shell process behind it.
struct ShellContext: Sendable, Equatable {
    var cwd: String
    var previousCwd: String?
    var environment: [String: String]
    /// Short names for longer commands (taken over from zsh at launch).
    var aliases: [String: String] = [:]
    /// Names only zsh can run: the functions its startup files define.
    var functions: Set<String> = []
    var lastExitCode: Int32 = 0

    var home: String { environment["HOME"] ?? NSHomeDirectory() }

    /// `path` made absolute against the folder the shell is in, with "~" as the home folder.
    func absolute(_ path: String) -> String {
        var p = path
        if p == "~" { p = home } else if p.hasPrefix("~/") { p = home + p.dropFirst(1) }
        if !p.hasPrefix("/") { p = cwd + "/" + p }
        return (p as NSString).standardizingPath
    }
}

/// Swiftty's own command language, kept small on purpose: one program with its arguments,
/// quoting, `$VARIABLES`, `~`, `*` and `?`, and `NAME=value` in front. Anything more
/// (pipes, redirection, loops, functions) is handed to zsh, with Swiftty's environment.
enum NativeShell {
    /// How a line will run.
    enum Action: Equatable {
        case empty
        /// Start a program directly.
        case run(path: String, arguments: [String], environment: [String: String])
        /// Something Swiftty does itself: "cd", "export", "unset", "exit", "clear".
        case builtin(name: String, arguments: [String])
        /// `NAME=value` alone: set variables.
        case assign([String: String])
        /// Leave the whole line to zsh.
        case zsh(reason: String)
        case notFound(name: String, message: String)
        /// The line isn't finished (an open quote).
        case incomplete(String)
    }

    /// A stretch of the typed text, for coloring it in the prompt.
    struct Span: Equatable {
        enum Kind { case command, option, string, variable, assignment, shellSyntax }
        var range: NSRange
        var kind: Kind
    }

    struct Plan: Equatable {
        var action: Action
        var spans: [Span] = []
        /// Set when the command name was an alias: what it stood for.
        var alias: String?
        /// How many arguments `*` and `?` turned into, when any did.
        var globbed: Int?
    }

    static let builtins: Set<String> = ["cd", "export", "unset", "exit", "clear"]

    /// Words that only mean something inside zsh.
    static let zshWords: Set<String> = [
        ".", "source", "eval", "exec", "alias", "unalias", "setopt", "unsetopt", "function", "autoload",
        "typeset", "local", "declare", "read", "for", "while", "until", "if", "case", "select", "repeat",
        "[[", "((", "{", "time", "fg", "bg", "jobs", "wait", "disown", "pushd", "popd", "dirs", "history",
        "fc", "type", "whence", "where", "set", "builtin", "command", "noglob", "print", "trap", "ulimit",
        "umask", "bindkey", "compdef", "rehash", "hash", "let", "return", "shift", "zmodload", "zstyle",
    ]

    // MARK: Words

    struct Word: Equatable {
        /// The word after quotes, backslashes, variables and "~".
        var text = ""
        /// The same, with everything that was quoted protected from file-name matching.
        var pattern = ""
        var hasGlob = false
        /// UTF-16 range in the typed text.
        var range = NSRange(location: 0, length: 0)
        /// For `NAME=value` typed without quotes around the name: where the value starts in `text`.
        var assignmentName: String?
        var valueStart = 0
    }

    enum Tokens: Equatable {
        case words([Word], spans: [Span])
        case zsh(reason: String, spans: [Span])
        case incomplete(String, spans: [Span])
    }

    private static func isNameStart(_ c: Character) -> Bool { c == "_" || (c.isASCII && c.isLetter) }
    private static func isNameChar(_ c: Character) -> Bool { c == "_" || (c.isASCII && (c.isLetter || c.isNumber)) }
    static func isName(_ s: String) -> Bool {
        guard let first = s.first, isNameStart(first) else { return false }
        return s.allSatisfy(isNameChar)
    }

    /// Split a line into words. Stops at the first thing only zsh understands.
    static func tokenize(_ text: String, state: ShellContext) -> Tokens {
        let chars = Array(text)
        // UTF-16 offset of every character, for ranges NSTextView understands.
        var offsets: [Int] = []
        offsets.reserveCapacity(chars.count + 1)
        var total = 0
        for c in chars { offsets.append(total); total += c.utf16.count }
        offsets.append(total)

        var words: [Word] = []
        var spans: [Span] = []
        var word: Word?
        var i = 0

        func range(_ from: Int, _ to: Int) -> NSRange { NSRange(location: offsets[from], length: offsets[to] - offsets[from]) }
        func begin() { if word == nil { word = Word(range: NSRange(location: offsets[i], length: 0)) } }
        func literal(_ c: Character) {
            begin()
            word!.text.append(c)
            if "*?[]\\".contains(c) { word!.pattern.append("\\") }
            word!.pattern.append(c)
        }
        func literal(_ s: String) { for c in s { literal(c) } }
        func end() {
            guard var w = word else { return }
            w.range.length = offsets[i] - w.range.location
            words.append(w)
            word = nil
        }
        /// At a "$": the variable's value and how many characters it took, or nil for a plain "$".
        func variable(at start: Int) -> (value: String, length: Int)? {
            let next = start + 1
            guard next < chars.count else { return nil }
            if chars[next] == "?" { return (String(state.lastExitCode), 2) }
            if chars[next] == "{" {
                guard let close = chars[next...].firstIndex(of: "}") else { return nil }
                let name = String(chars[(next + 1)..<close])
                guard isName(name) else { return nil }
                return (state.environment[name] ?? "", close - start + 1)
            }
            guard isNameStart(chars[next]) else { return nil }
            var e = next
            while e < chars.count, isNameChar(chars[e]) { e += 1 }
            return (state.environment[String(chars[next..<e])] ?? "", e - start)
        }
        func stop(_ reason: String, length: Int = 1) -> Tokens {
            spans.append(Span(range: range(i, min(i + length, chars.count)), kind: .shellSyntax))
            return .zsh(reason: reason, spans: spans)
        }

        while i < chars.count {
            let c = chars[i]
            switch c {
            case " ", "\t":
                end()
                i += 1
            case "\n":
                return stop("several lines")
            case "\\":
                guard i + 1 < chars.count else { return .incomplete("Nothing after the backslash", spans: spans) }
                literal(chars[i + 1])
                i += 2
            case "'":
                guard let close = chars[(i + 1)...].firstIndex(of: "'") else {
                    spans.append(Span(range: range(i, chars.count), kind: .string))
                    return .incomplete("Missing closing '", spans: spans)
                }
                begin()
                literal(String(chars[(i + 1)..<close]))
                spans.append(Span(range: range(i, close + 1), kind: .string))
                i = close + 1
            case "\"":
                begin()
                let open = i
                var j = i + 1
                var closed = false
                var variables: [Span] = []
                while j < chars.count {
                    let d = chars[j]
                    if d == "\"" { closed = true; break }
                    if d == "\\", j + 1 < chars.count, "\"\\$`".contains(chars[j + 1]) {
                        literal(chars[j + 1]); j += 2
                    } else if d == "`" || (d == "$" && j + 1 < chars.count && chars[j + 1] == "(") {
                        i = j
                        return stop("command substitution")
                    } else if d == "$", let v = variable(at: j) {
                        literal(v.value)
                        variables.append(Span(range: range(j, j + v.length), kind: .variable))
                        j += v.length
                    } else {
                        literal(d); j += 1
                    }
                }
                spans.append(Span(range: range(open, closed ? j + 1 : chars.count), kind: .string))
                spans += variables
                guard closed else { return .incomplete("Missing closing \"", spans: spans) }
                i = j + 1
            case "$":
                if i + 1 < chars.count, chars[i + 1] == "(" { return stop("command substitution", length: 2) }
                if let v = variable(at: i) {
                    literal(v.value)
                    spans.append(Span(range: range(i, i + v.length), kind: .variable))
                    i += v.length
                } else {
                    literal(c); i += 1
                }
            case "`":
                return stop("command substitution")
            case "|":
                return stop("a pipe", length: i + 1 < chars.count && chars[i + 1] == "|" ? 2 : 1)
            case "&":
                let double = i + 1 < chars.count && chars[i + 1] == "&"
                return stop(double ? "several commands" : "a background job", length: double ? 2 : 1)
            case ";":
                return stop("several commands")
            case "<", ">":
                return stop("redirection")
            case "(", ")":
                return stop("a subshell")
            case "*", "?":
                begin()
                word!.text.append(c)
                word!.pattern.append(c)
                word!.hasGlob = true
                i += 1
            case "~" where word == nil && (i + 1 == chars.count || " \t/".contains(chars[i + 1])):
                literal(state.home)
                i += 1
            case "=" where word != nil && word!.assignmentName == nil && isName(word!.text)
                    && word!.range.location + (word!.text as NSString).length == offsets[i]:
                // NAME= typed plainly (no quotes or variables in the name).
                word!.assignmentName = word!.text
                literal(c)
                word!.valueStart = word!.text.count
                i += 1
            default:
                literal(c)
                i += 1
            }
        }
        end()
        return .words(words, spans: spans)
    }

    // MARK: Planning

    /// Work out how `text` will run, without running anything.
    static func plan(_ text: String, state: ShellContext) -> Plan {
        plan(text, state: state, expanded: [])
    }

    private static func plan(_ text: String, state: ShellContext, expanded: Set<String>) -> Plan {
        let words: [Word]
        var spans: [Span]
        switch tokenize(text, state: state) {
        case .zsh(let reason, let s): return Plan(action: .zsh(reason: reason), spans: s)
        case .incomplete(let message, let s): return Plan(action: .incomplete(message), spans: s)
        case .words(let w, let s): (words, spans) = (w, s)
        }
        guard !words.isEmpty else { return Plan(action: .empty) }

        // NAME=value words in front set variables (for this command, or for good when alone).
        var assignments: [String: String] = [:]
        var rest = words[...]
        while let first = rest.first, let name = first.assignmentName {
            assignments[name] = String(first.text.dropFirst(first.valueStart))
            spans.insert(Span(range: first.range, kind: .assignment), at: 0)
            rest = rest.dropFirst()
        }
        guard let command = rest.first else { return Plan(action: .assign(assignments), spans: spans) }
        spans.insert(Span(range: command.range, kind: .command), at: 0)
        for word in rest.dropFirst() where word.text.hasPrefix("-") {
            spans.insert(Span(range: word.range, kind: .option), at: 0)
        }

        let name = command.text
        let typedPlainly = (text as NSString).substring(with: command.range) == name
        if typedPlainly {
            // An alias stands for the start of another line: plan that one.
            if let value = state.aliases[name], !expanded.contains(name), expanded.count < 8 {
                let ns = text as NSString
                let line = ns.substring(to: command.range.location) + value + ns.substring(from: NSMaxRange(command.range))
                var sub = plan(line, state: state, expanded: expanded.union([name]))
                sub.spans = spans
                sub.alias = sub.alias ?? value
                if case .zsh = sub.action { sub.action = .zsh(reason: "an alias that needs zsh") }
                return sub
            }
            if state.functions.contains(name) { return Plan(action: .zsh(reason: "a zsh function"), spans: spans) }
            if zshWords.contains(name) { return Plan(action: .zsh(reason: "a zsh command"), spans: spans) }
        }

        // File names for * and ?.
        var arguments: [String] = []
        var globbed: Int?
        for word in rest.dropFirst() {
            if word.hasGlob, let matches = glob(word.pattern, cwd: state.cwd), !matches.isEmpty {
                arguments += matches
                globbed = (globbed ?? 0) + matches.count
            } else {
                arguments.append(word.text)
            }
        }

        var plan = Plan(action: .empty, spans: spans, globbed: globbed)
        if typedPlainly, builtins.contains(name) {
            plan.action = .builtin(name: name, arguments: arguments)
            return plan
        }
        let fm = FileManager.default
        var environment = state.environment
        environment.merge(assignments) { $1 }
        if name.contains("/") {
            let path = state.absolute(name)
            var isDirectory: ObjCBool = false
            if !fm.fileExists(atPath: path, isDirectory: &isDirectory) {
                plan.action = .notFound(name: name, message: "No such file")
            } else if isDirectory.boolValue {
                // A folder by itself: go there.
                plan.action = arguments.isEmpty ? .builtin(name: "cd", arguments: [name])
                    : .notFound(name: name, message: "That is a folder")
            } else if fm.isExecutableFile(atPath: path) {
                plan.action = .run(path: path, arguments: arguments, environment: environment)
            } else {
                plan.action = .notFound(name: name, message: "Not a program (no permission to run it)")
            }
            return plan
        }
        if let path = find(name, path: environment["PATH"] ?? "", cwd: state.cwd) {
            plan.action = .run(path: path, arguments: arguments, environment: environment)
        } else {
            plan.action = .notFound(name: name, message: "No program called \(name)")
        }
        return plan
    }

    /// The first runnable file called `name` in the PATH's folders.
    static func find(_ name: String, path: String, cwd: String) -> String? {
        let fm = FileManager.default
        for dir in path.split(separator: ":", omittingEmptySubsequences: false) {
            let folder = dir.isEmpty ? cwd : dir.hasPrefix("/") ? String(dir) : cwd + "/" + dir
            let candidate = folder + "/" + name
            var isDirectory: ObjCBool = false
            if fm.fileExists(atPath: candidate, isDirectory: &isDirectory), !isDirectory.boolValue,
               fm.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    /// The files a pattern with * or ? matches, relative when the pattern is; nil when it fails.
    static func glob(_ pattern: String, cwd: String) -> [String]? {
        let relative = !pattern.hasPrefix("/")
        var prefix = ""
        if relative {
            for c in cwd {
                if "*?[]\\".contains(c) { prefix.append("\\") }
                prefix.append(c)
            }
            prefix.append("/")
        }
        var g = glob_t()
        defer { globfree(&g) }
        guard Darwin.glob(prefix + pattern, 0, nil, &g) == 0 else { return nil }
        var out: [String] = []
        let skip = relative ? cwd.utf8.count + 1 : 0
        for n in 0..<Int(g.gl_pathc) {
            guard let p = g.gl_pathv[n] else { continue }
            let full = String(cString: p)
            out.append(relative ? String(decoding: full.utf8.dropFirst(skip), as: UTF8.self) : full)
        }
        return out
    }
}
