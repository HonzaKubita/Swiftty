import CryptoKit
import Foundation
import JavaScriptCore
import os

// Plugins are JavaScript files. A file calls `swiftty.plugin({...})` once with what it is
// (id, name, …), the commands it completes, and an `activate()` function. From there it
// works like an editor extension: it subscribes to what happens in tabs (`swiftty.on`),
// asks a tab's machine things (`tab.run`, `tab.read`), keeps timers, talks to the network,
// and says what it wants shown (`tab.setPills`). Nothing runs for a plugin that didn't
// subscribe to it. PLUGINS.md documents the whole API.
//
// Every plugin has a JavaScript context of its own; all of them share one virtual machine
// (one heap, one collector), and all of it runs on the main actor.

/// Something that happened in a tab, which plugins can subscribe to by name.
enum PluginEvent: Sendable {
    /// A tab is there (it opened, or the plugin was just switched on).
    case tabOpened
    case tabClosed
    /// The tab waits for a command: it just opened, or a command ended.
    case prompt
    case directoryChanged(from: String)
    case environmentChanged
    case commandStarted(command: String)
    case commandFinished(command: String, exitCode: Int, seconds: Double)

    var name: String {
        switch self {
        case .tabOpened: "tabOpened"
        case .tabClosed: "tabClosed"
        case .prompt: "prompt"
        case .directoryChanged: "directoryChanged"
        case .environmentChanged: "environmentChanged"
        case .commandStarted: "commandStarted"
        case .commandFinished: "commandFinished"
        }
    }

    /// What a handler gets besides the tab.
    var details: [String: Any] {
        switch self {
        case .directoryChanged(let from): ["from": from]
        case .commandStarted(let command): ["command": command]
        case .commandFinished(let command, let exitCode, let seconds): ["command": command, "exitCode": exitCode, "seconds": seconds]
        default: [:]
        }
    }
}

/// A tab as plugins see it: what Swiftty knows about it, and what a plugin may ask of the
/// machine it is on. Everything asked goes through the tab's backend, so a plugin works
/// the same for a tab on this Mac and one on a server.
@MainActor
final class PluginTab {
    struct Output: Sendable {
        var code: Int
        var out: String
    }

    /// What the tab and its machine can be asked. Left as it is, nothing answers.
    struct Machine {
        /// Run a program (no terminal) in the tab's folder, or `folder`; nil when it couldn't be asked.
        var run: @MainActor (_ arguments: [String], _ folder: String?, _ limit: Int?) async -> Output? = { _, _, _ in nil }
        /// A text file's contents.
        var read: @MainActor (_ path: String) async -> String? = { _ in nil }
        /// Write a text file; false when it couldn't be written.
        var write: @MainActor (_ path: String, _ text: String) async -> Bool = { _, _ in false }
        /// What a folder holds.
        var list: @MainActor (_ folder: String) async -> [DirectoryEntry]? = { _ in nil }
        /// Put text into the command line, at the caret.
        var insert: @MainActor (_ text: String) -> Void = { _ in }
        /// Run a line as if it was typed and Return pressed; false when the tab is busy.
        var submit: @MainActor (_ line: String) -> Bool = { _ in false }
    }

    nonisolated let id = UUID()
    var snapshot: ShellSnapshot
    /// The machine's name as the app shows it ("This Mac", "build-server").
    var hostName: String
    var machine: Machine
    /// Called when the plugins' pills for this tab changed.
    var onPills: (([StatusPill]) -> Void)?

    /// Each plugin's pills for the tab, by plugin id.
    private var pills: [String: [StatusPill]] = [:]

    private final class Weak { weak var tab: PluginTab?; init(_ tab: PluginTab) { self.tab = tab } }
    private static var live: [UUID: Weak] = [:]

    init(snapshot: ShellSnapshot = ShellSnapshot(), hostName: String = "", machine: Machine = Machine()) {
        self.snapshot = snapshot
        self.hostName = hostName
        self.machine = machine
        self.snapshot.tab = id
    }

    /// The tab is open: plugins can find it (`swiftty.tabs`, completions).
    func open() {
        Self.live = Self.live.filter { $0.value.tab != nil }
        Self.live[id] = Weak(self)
    }

    func close() { Self.live[id] = nil }

    /// The tab a snapshot was taken of, while it is open.
    static func find(_ id: UUID?) -> PluginTab? { id.flatMap { live[$0]?.tab } }

    /// Every open tab.
    static var all: [PluginTab] { live.values.compactMap(\.tab) }

    func pills(of plugin: String) -> [StatusPill] { pills[plugin] ?? [] }

    /// A plugin's pills for the tab, replacing what it showed before.
    func setPills(_ new: [StatusPill], of plugin: String) {
        guard pills[plugin] ?? [] != new else { return }
        pills[plugin] = new.isEmpty ? nil : new
        publish()
    }

    /// Forget the pills of plugins that are no longer on. `order` is the plugins that are, in the order their pills show.
    func keepPills(of order: [String]) {
        self.order = order
        pills = pills.filter { order.contains($0.key) }
        publish()
    }

    private var order: [String] = []

    private func publish() {
        var seen = Set<String>()
        let known = order.flatMap { pills[$0] ?? [] }
        let others = pills.filter { !order.contains($0.key) }.sorted { $0.key < $1.key }.flatMap(\.value)
        onPills?((known + others).filter { seen.insert($0.id).inserted })
    }
}

/// One loaded plugin: a JavaScript file and the context it runs in.
@MainActor
final class PluginScript: Identifiable {
    struct LoadError: Error, CustomStringConvertible {
        var description: String
    }

    nonisolated let id: String
    let name: String
    let summary: String
    let symbol: String
    /// Where its pills stand among the plugins': lower first (100 when it doesn't say).
    let order: Double
    /// The file it was loaded from.
    let file: URL
    /// The SHA-256 of the file's text, to tell whether the repository has a newer one.
    let digest: String
    private(set) var commands: [CommandSpec] = []
    /// What last went wrong while it ran, if anything.
    private(set) var problem: String?
    private(set) var isActive = false

    private let context: JSContext
    private let definition: JSValue
    private let thrown = Thrown()
    private let me = Me()

    private var handlers: [String: [(id: Int, function: JSValue)]] = [:]
    private var nextID = 1
    private var timers: [Int: Task<Void, Never>] = [:]
    /// The object each open tab is to this plugin: the same one every time, so a plugin
    /// can keep what it learned about a tab on it.
    private var tabObjects: [UUID: JSValue] = [:]
    /// The tabs and events whose handlers are still running.
    private var running: [Occasion: Run] = [:]

    /// An event in a tab, by name: the same one again while its handlers run doesn't start them twice.
    private struct Occasion: Hashable {
        var tab: UUID
        var event: String
    }

    /// How far a tab's handlers for an event are.
    private enum Run {
        /// They run, and it hasn't happened again since they started.
        case once
        /// They run, and it happened again meanwhile: they run once more when they are done, for this latest one.
        case again(PluginEvent)
    }

    private final class Thrown { var last: String? }
    private final class Me { weak var script: PluginScript? }

    /// One heap and one garbage collector for every plugin.
    private static let machine = JSVirtualMachine()
    /// How long a promise may take before whoever waits for it goes on without it.
    private static let patience = Duration.seconds(30)
    /// What plugins print (console.log) and what goes wrong in them, in Console.
    nonisolated static let log = Logger.swiftty("plugins")

    private static let prelude = #"""
    var swiftty = {
      plugin(definition) { __swiftty_register(definition); },
      // Subscribe to something that happens in tabs. Returns a function that unsubscribes.
      on(event, handler) {
        const id = __swiftty_on(String(event), handler);
        if (id < 0) throw new Error("swiftty.on() works from activate() on, not while the file is read");
        return () => __swiftty_off(id);
      },
      get tabs() { return __swiftty_tabs(); },
      // A text's lines, trimmed, without the empty ones.
      lines(text) { return String(text == null ? "" : text).split(/\r?\n/).map(l => l.trim()).filter(l => l); },
      async fetch(url, options) {
        const response = await __swiftty_fetch(String(url), options || {});
        response.json = () => JSON.parse(response.text);
        return response;
      },
      storage: {
        get(key, fallback) { const found = __swiftty_get(String(key)); return found == null ? fallback : JSON.parse(found); },
        set(key, value) { __swiftty_set(String(key), value === undefined ? null : JSON.stringify(value)); },
      },
    };
    function setTimeout(handler, ms, ...rest) { return __swiftty_timer(() => handler(...rest), Number(ms) || 0, false); }
    function setInterval(handler, ms, ...rest) { return __swiftty_timer(() => handler(...rest), Math.max(Number(ms) || 0, 50), true); }
    function clearTimeout(id) { __swiftty_clear(id); }
    var clearInterval = clearTimeout;
    var console = { log(...parts) { __swiftty_log(parts.map(String).join(" ")); } };
    console.info = console.warn = console.error = console.debug = console.log;
    """#

    convenience init(contentsOf file: URL) throws {
        guard let data = try? Data(contentsOf: file), let source = String(data: data, encoding: .utf8) else {
            throw LoadError(description: "couldn't be read as text")
        }
        try self.init(source: source, file: file)
    }

    init(source: String, file: URL = URL(fileURLWithPath: "/dev/null/plugin.js")) throws {
        guard let context = JSContext(virtualMachine: Self.machine) else { throw LoadError(description: "JavaScript isn't available") }
        self.context = context
        self.file = file
        digest = Self.digest(of: Data(source.utf8))
        context.name = file.lastPathComponent
        let thrown = thrown, me = me
        context.exceptionHandler = { _, exception in thrown.last = exception.map(Self.describe) ?? "an error" }

        var definitions: [JSValue] = []
        let label = file.lastPathComponent
        func native(_ name: String, _ block: Any) {
            context.setObject(unsafeBitCast(block, to: AnyObject.self), forKeyedSubscript: name as NSString)
        }
        native("__swiftty_register", { definitions.append($0) } as @convention(block) (JSValue) -> Void)
        // A plugin's own words, for whoever writes it to read: nothing is kept from the log.
        native("__swiftty_log", { text in
            Self.log.notice("[\(label, privacy: .public)] \(text, privacy: .public)")
        } as @convention(block) (String) -> Void)
        native("__swiftty_on", { name, handler in me.script?.subscribe(name, handler) ?? -1 } as @convention(block) (String, JSValue) -> Int)
        native("__swiftty_off", { id in me.script?.unsubscribe(id) } as @convention(block) (Int) -> Void)
        native("__swiftty_tabs", { me.script?.openTabs() ?? [] } as @convention(block) () -> [JSValue])
        native("__swiftty_timer", { handler, ms, repeats in
            me.script?.timer(handler, milliseconds: ms, repeats: repeats) ?? 0
        } as @convention(block) (JSValue, Double, Bool) -> Int)
        native("__swiftty_clear", { id in me.script?.clearTimer(id) } as @convention(block) (Int) -> Void)
        native("__swiftty_fetch", { url, options in me.script?.fetch(url, options) } as @convention(block) (String, JSValue) -> JSValue?)
        native("__swiftty_get", { key in me.script?.stored[key] } as @convention(block) (String) -> String?)
        native("__swiftty_set", { key, value in
            me.script?.store(key, value.isString ? value.toString() : nil)
        } as @convention(block) (String, JSValue) -> Void)

        context.evaluateScript(Self.prelude)
        context.evaluateScript(source, withSourceURL: file)
        // The context keeps no way back to what the file registered.
        context.setObject(JSValue(undefinedIn: context), forKeyedSubscript: "__swiftty_register" as NSString)
        if let problem = thrown.last { throw LoadError(description: problem) }
        guard let definition = definitions.first, definitions.count == 1, definition.isObject else {
            throw LoadError(description: definitions.isEmpty ? "the file never calls swiftty.plugin({ … })"
                                                              : "the file calls swiftty.plugin more than once")
        }
        self.definition = definition

        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-_")
        guard let id = Self.string(definition, "id"), !id.isEmpty, id.allSatisfy(allowed.contains) else {
            throw LoadError(description: "\"id\" must be lowercase letters, digits, - or _")
        }
        self.id = id
        name = Self.string(definition, "name") ?? id
        summary = Self.string(definition, "summary") ?? "A plugin, from \(file.lastPathComponent)."
        symbol = Self.string(definition, "symbol") ?? "puzzlepiece.extension"
        if let order = definition.forProperty("order"), order.isNumber { self.order = order.toDouble() } else { order = 100 }
        for old in ["state", "pills"] where Self.isFunction(definition.forProperty(old)) {
            throw LoadError(description: "\"\(old)\" is how plugins worked before events: subscribe in activate() and call tab.setPills() instead (see PLUGINS.md)")
        }
        if let commands = definition.forProperty("commands"), !commands.isUndefined {
            guard commands.isArray else { throw LoadError(description: "\"commands\" must be a list") }
            self.commands = try Self.items(commands).enumerated().map { try command($1, at: "commands[\($0)]") }
        }
        me.script = self
    }

    nonisolated static func digest(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Reading JavaScript values

    private static func describe(_ exception: JSValue) -> String {
        var text = exception.toString() ?? "an error"
        if let line = exception.forProperty("line"), line.isNumber { text += " (line \(line.toInt32()))" }
        return text
    }

    private static func string(_ object: JSValue?, _ key: String) -> String? {
        guard let value = object?.forProperty(key), value.isString else { return nil }
        return value.toString()
    }

    private static func flag(_ object: JSValue?, _ key: String) -> Bool {
        guard let value = object?.forProperty(key), value.isBoolean else { return false }
        return value.toBool()
    }

    private static func items(_ list: JSValue?) -> [JSValue] {
        guard let list, list.isArray else { return [] }
        let count = Int(list.forProperty("length").toInt32())
        return (0..<max(count, 0)).compactMap { list.atIndex($0) }
    }

    private static func isFunction(_ value: JSValue?) -> Bool {
        guard let value, value.isObject, let function = value.context.objectForKeyedSubscript("Function") else { return false }
        return value.isInstance(of: function)
    }

    /// Whatever the last call threw, once.
    @discardableResult
    private func takeProblem() -> String? {
        defer { thrown.last = nil }
        if let said = thrown.last {
            problem = said
            Self.log.error("[\(self.file.lastPathComponent, privacy: .public)] \(said, privacy: .public)")
        }
        return thrown.last
    }

    // MARK: Commands

    private func command(_ value: JSValue, at path: String) throws -> CommandSpec {
        guard value.isObject, let name = Self.string(value, "name"), !name.isEmpty else {
            throw LoadError(description: "missing \"name\" at \(path)")
        }
        let here = "\(path) (\(name))"
        var arguments: [ArgumentSource]?
        if let list = value.forProperty("arguments"), !list.isUndefined {
            guard list.isArray else { throw LoadError(description: "\"arguments\" must be a list at \(here)") }
            arguments = try Self.items(list).map { try source($0, at: here) }
        }
        return CommandSpec(
            name, Self.string(value, "summary"),
            aliases: Self.items(value.forProperty("aliases")).compactMap { $0.isString ? $0.toString() : nil },
            subcommands: try Self.items(value.forProperty("subcommands")).enumerated().map {
                try command($1, at: "\(here).subcommands[\($0)]")
            },
            options: try Self.items(value.forProperty("options")).map { option in
                var names = Self.items(option.forProperty("names")).compactMap { $0.isString ? $0.toString() : nil }
                if option.isString { names = [option.toString()] }
                if let one = Self.string(option, "name") { names.append(one) }
                guard !names.isEmpty else { throw LoadError(description: "an option needs \"names\" at \(here)") }
                var argument: ArgumentSource?
                if let given = option.forProperty("argument"), !given.isUndefined { argument = try source(given, at: here) }
                return CommandSpec.Option(names: names, summary: Self.string(option, "summary"), argument: argument,
                                          hint: Self.string(option, "hint"))
            },
            arguments: arguments,
            hints: Self.items(value.forProperty("hints")).compactMap { hint in
                if hint.isString { return ArgumentHint(hint.toString()) }
                guard let name = Self.string(hint, "name") else { return nil }
                return ArgumentHint(name, Self.string(hint, "summary"), optional: Self.flag(hint, "optional"),
                                    repeats: Self.flag(hint, "repeats"), symbol: Self.string(hint, "symbol"))
            })
    }

    /// "files", "directories", a list of words, a function, or { values, kind, symbol }.
    private func source(_ value: JSValue, at path: String) throws -> ArgumentSource {
        if value.isString {
            switch value.toString() {
            case "files": return .files
            case "directories", "folders": return .directories
            default:
                throw LoadError(description: "unknown argument source \"\(value.toString() ?? "")\" at \(path) (use \"files\", \"directories\", a list of words or a function)")
            }
        }
        var kind = Completion.Kind.value
        var values = value
        if value.isObject, !value.isArray, !Self.isFunction(value) {
            kind = Self.kind(value) ?? .value
            guard let given = value.forProperty("values"), given.isArray || Self.isFunction(given) else {
                throw LoadError(description: "an argument source needs \"values\" (a list or a function) at \(path)")
            }
            values = given
        }
        if values.isArray {
            let fixed = Self.completions(values, kind: kind)
            return .custom { _ in fixed }
        }
        guard Self.isFunction(values) else {
            throw LoadError(description: "an argument source must be \"files\", \"directories\", a list or a function at \(path)")
        }
        return .custom { [weak self] request in await self?.values(from: values, kind: kind, for: request) ?? [] }
    }

    /// What a plugin's function lists as an argument's values.
    private func values(from function: JSValue, kind: Completion.Kind, for request: CompletionRequest) async -> [Completion] {
        // A snapshot of a tab that is gone (or never was one) still completes, with nothing to ask.
        let tab = PluginTab.find(request.shell.tab) ?? PluginTab(snapshot: request.shell)
        let asked = JSValue(newObjectIn: context)!
        asked.setObject(request.words, forKeyedSubscript: "words" as NSString)
        asked.setObject(request.current, forKeyedSubscript: "current" as NSString)
        asked.setObject(object(for: tab), forKeyedSubscript: "tab" as NSString)
        guard let listed = await settle(function.call(withArguments: [asked])) else { return [] }
        return Self.completions(listed, kind: kind)
    }

    private static let kinds: [String: Completion.Kind] = [
        "command": .command, "subcommand": .subcommand, "option": .option, "file": .file, "folder": .folder,
        "branch": .branch, "environment": .environment, "value": .value,
    ]

    private static func kind(_ object: JSValue) -> Completion.Kind? {
        if let symbol = string(object, "symbol") { return .symbol(symbol) }
        return string(object, "kind").flatMap { kinds[$0] }
    }

    /// Rows from a list of words, or of { text, detail, kind, symbol }.
    private static func completions(_ list: JSValue, kind: Completion.Kind) -> [Completion] {
        items(list).compactMap { item in
            if item.isString || item.isNumber { return Completion(item.toString(), kind: kind) }
            guard let text = string(item, "text") ?? string(item, "name"), !text.isEmpty else { return nil }
            return Completion(text, kind: self.kind(item) ?? kind, detail: string(item, "detail"))
        }
    }

    private static func pills(_ list: JSValue?, plugin: PluginScript) -> [StatusPill] {
        items(list).enumerated().compactMap { index, pill in
            guard let text = string(pill, "text"), !text.isEmpty else { return nil }
            return StatusPill(id: plugin.id + "." + (string(pill, "id") ?? "pill\(index)"),
                              symbol: string(pill, "symbol") ?? plugin.symbol, text: text,
                              tint: StatusPill.Tint(name: string(pill, "tint")), help: string(pill, "help"),
                              shrinks: flag(pill, "shrinks"), run: string(pill, "run"))
        }
    }

    // MARK: Waiting for JavaScript

    /// A promise that resolves with what `work` returns.
    private func promise(_ work: @escaping @MainActor () async -> Any?) -> JSValue {
        JSValue(newPromiseIn: context) { resolve, _ in
            Task { @MainActor in
                let value = await work()
                resolve?.call(withArguments: [value ?? NSNull()])
            }
        }
    }

    /// One wait for a promise. It ends once, with whatever comes first: the promise
    /// settles, it takes too long, or the task that waits is cancelled.
    @MainActor
    private final class Wait {
        var continuation: CheckedContinuation<Void, Never>?
        var timeout: Task<Void, Never>?
        private(set) var result: JSValue?

        var isOver: Bool { continuation == nil }

        func end(_ result: JSValue?) {
            guard let continuation else { return }
            self.continuation = nil
            timeout?.cancel()
            timeout = nil
            self.result = result
            continuation.resume()
        }
    }

    /// What a call returned, waiting for it when it is a promise. Nil when it threw,
    /// was rejected, returned nothing, took too long, or the task that waits was cancelled.
    @discardableResult
    private func settle(_ value: JSValue?) async -> JSValue? {
        if takeProblem() != nil { return nil }
        guard let value, !value.isUndefined, !value.isNull else { return nil }
        guard value.isObject, Self.isFunction(value.forProperty("then")) else { return value }

        let wait = Wait()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                wait.continuation = continuation
                let fulfilled: @convention(block) (JSValue) -> Void = { wait.end($0) }
                let rejected: @convention(block) (JSValue) -> Void = { [weak self] reason in
                    // Nobody waits any more (it took too long, or was cancelled): why it failed
                    // in the end is not the next call's problem.
                    guard !wait.isOver else { return }
                    self?.thrown.last = Self.describe(reason)
                    wait.end(nil)
                }
                value.invokeMethod("then", withArguments: [unsafeBitCast(fulfilled, to: AnyObject.self),
                                                           unsafeBitCast(rejected, to: AnyObject.self)])
                // Something with a `then` of its own may have answered on the spot.
                guard !wait.isOver else { return }
                // A promise nothing ever settles must not keep the next event waiting for good.
                wait.timeout = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: Self.patience) } catch { return }   // cancelled: it settled in time
                    guard !wait.isOver else { return }
                    self?.thrown.last = "a promise was never settled"
                    wait.end(nil)
                }
            }
        } onCancel: {
            Task { @MainActor in wait.end(nil) }
        }
        takeProblem()
        guard let result = wait.result, !result.isUndefined, !result.isNull else { return nil }
        return result
    }

    // MARK: The tab, as the plugin sees it

    /// The plugin's object for a tab, brought up to date. An open tab is always the same
    /// object, so what the plugin put on it is still there.
    fileprivate func object(for tab: PluginTab) -> JSValue {
        let isOpen = PluginTab.find(tab.id) === tab
        let object = tabObjects[tab.id] ?? makeObject(for: tab)
        if isOpen { tabObjects[tab.id] = object }
        let shell = tab.snapshot
        func set(_ value: Any?, _ key: String) { object.setObject(value ?? NSNull(), forKeyedSubscript: key as NSString) }
        set(shell.cwd, "cwd")
        set(shell.home, "home")
        set(shell.environment, "env")
        set(shell.isLocal, "isLocal")
        set(tab.hostName, "host")
        set(shell.lastExitCode.map { Int($0) }, "lastExit")
        return object
    }

    private func makeObject(for tab: PluginTab) -> JSValue {
        let object = JSValue(newObjectIn: context)!
        func set(_ key: String, _ function: Any) {
            object.setObject(unsafeBitCast(function, to: AnyObject.self), forKeyedSubscript: key as NSString)
        }
        object.setObject(tab.id.uuidString, forKeyedSubscript: "id" as NSString)

        // tab.run("git", "status", "--short", { dir: "sub" }) → { ok, code, out, text, lines }
        set("run", { [weak self, weak tab] in
            guard let self else { return nil }
            var arguments: [String] = []
            var folder: String?
            var limit: Int?
            for given in JSContext.currentArguments() as? [JSValue] ?? [] {
                if given.isString || given.isNumber {
                    arguments.append(given.toString())
                } else if given.isArray {
                    arguments += Self.items(given).map { $0.toString() }
                } else if given.isObject {
                    folder = Self.string(given, "dir") ?? Self.string(given, "folder")
                    if let bytes = given.forProperty("limit"), bytes.isNumber { limit = Int(bytes.toInt32()) }
                }
            }
            return self.promise {
                let result = await tab?.machine.run(arguments, folder, limit)
                let out = result?.out ?? ""
                let lines = out.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                return ["ok": result?.code == 0, "code": result?.code ?? -1, "out": out,
                        "text": out.trimmingCharacters(in: .whitespacesAndNewlines), "lines": lines] as [String: Any]
            }
        } as @convention(block) () -> JSValue?)

        // tab.read("package.json") → the text, or null
        set("read", { [weak self, weak tab] path in
            self?.promise { await tab?.machine.read(path) }
        } as @convention(block) (String) -> JSValue?)

        // tab.write("notes.txt", text) → true when it was written
        set("write", { [weak self, weak tab] path, text in
            self?.promise { await tab?.machine.write(path, text) ?? false }
        } as @convention(block) (String, String) -> JSValue?)

        // tab.list("src") → [{ name, isFolder, isProgram }], empty when it can't be read
        set("list", { [weak self, weak tab] folder in
            let folder = folder.isString ? folder.toString() ?? "." : "."
            return self?.promise {
                guard let tab else { return [] as [Any] }
                let entries = await tab.machine.list(tab.snapshot.resolved(folder == "." ? "" : folder)) ?? []
                return entries.map { ["name": $0.name, "isFolder": $0.isDirectory, "isProgram": $0.isExecutable] as [String: Any] }
            }
        } as @convention(block) (JSValue) -> JSValue?)

        set("abbreviate", { [weak tab] path in tab?.snapshot.abbreviated(path) ?? path } as @convention(block) (String) -> String)
        set("resolve", { [weak tab] path in tab?.snapshot.resolved(path) ?? path } as @convention(block) (String) -> String)

        // tab.setPills([{ text, symbol, tint, help, id, shrinks }]): what this plugin shows for the tab
        set("setPills", { [weak self, weak tab] list in
            guard let self, self.isActive else { return }
            tab?.setPills(Self.pills(list, plugin: self), of: self.id)
        } as @convention(block) (JSValue) -> Void)

        // tab.insert("text"): into the command line. tab.submit("make test"): run a line.
        set("insert", { [weak tab] text in tab?.machine.insert(text) } as @convention(block) (String) -> Void)
        set("submit", { [weak tab] line in tab?.machine.submit(line) ?? false } as @convention(block) (String) -> Bool)
        return object
    }

    private func openTabs() -> [JSValue] {
        guard isActive else { return [] }
        return PluginTab.all.map { object(for: $0) }
    }

    // MARK: Events

    private func subscribe(_ name: String, _ handler: JSValue) -> Int {
        guard Self.isFunction(handler) else { return 0 }
        nextID += 1
        handlers[name, default: []].append((nextID, handler))
        return nextID
    }

    private func unsubscribe(_ id: Int) {
        for name in handlers.keys { handlers[name]?.removeAll { $0.id == id } }
    }

    /// True when the plugin wants to hear of this.
    func listens(to event: PluginEvent) -> Bool { isActive && handlers[event.name]?.isEmpty == false }

    /// Switch the plugin on: it subscribes to what it wants to hear of.
    func activate() {
        guard !isActive else { return }
        isActive = true
        if Self.isFunction(definition.forProperty("activate")) {
            definition.invokeMethod("activate", withArguments: [])
            takeProblem()
        }
    }

    /// Switch it off for good: its subscriptions, timers and what it kept about tabs go.
    func deactivate() {
        guard isActive else { return }
        if Self.isFunction(definition.forProperty("deactivate")) {
            definition.invokeMethod("deactivate", withArguments: [])
            takeProblem()
        }
        isActive = false
        handlers = [:]
        timers.values.forEach { $0.cancel() }
        timers = [:]
        tabObjects = [:]
        running = [:]
    }

    /// Tell the plugin's handlers of something that happened in a tab, and wait for them.
    /// While a tab's handlers for an event still run, the same event doesn't start them a
    /// second time: they run once more when they are done, for the latest one. Cancelling
    /// the task that waits ends the waiting.
    func dispatch(_ event: PluginEvent, to tab: PluginTab) async {
        guard listens(to: event) || isClosing(event, tab) else { return }
        let occasion = Occasion(tab: tab.id, event: event.name)
        guard running[occasion] == nil else {
            running[occasion] = .again(event)
            return
        }
        running[occasion] = .once
        var next: PluginEvent? = event
        while let event = next, isActive, !Task.isCancelled {
            let object = object(for: tab)
            let details = event.details
            let started = (handlers[event.name] ?? []).map { $0.function.call(withArguments: [object, details]) }
            for value in started { await settle(value) }
            takeProblem()
            if case .again(let latest) = running[occasion] {
                next = latest
                running[occasion] = .once
            } else {
                next = nil
            }
        }
        running[occasion] = nil
        if case .tabClosed = event { tabObjects[tab.id] = nil }
    }

    private func isClosing(_ event: PluginEvent, _ tab: PluginTab) -> Bool {
        if case .tabClosed = event { return tabObjects[tab.id] != nil }
        return false
    }

    // MARK: Timers, the network, storage

    private func timer(_ handler: JSValue, milliseconds: Double, repeats: Bool) -> Int {
        guard isActive, Self.isFunction(handler) else { return 0 }
        nextID += 1
        let id = nextID
        timers[id] = Task { @MainActor [weak self] in
            repeat {
                try? await Task.sleep(for: .milliseconds(Int(max(milliseconds, 0))))
                guard !Task.isCancelled, let self, self.isActive else { return }
                await self.settle(handler.call(withArguments: []))
            } while repeats
            self?.timers[id] = nil
        }
        return id
    }

    private func clearTimer(_ id: Int) {
        timers.removeValue(forKey: id)?.cancel()
    }

    /// swiftty.fetch(url, { method, headers, body }) → { ok, status, text, headers }
    private func fetch(_ address: String, _ options: JSValue) -> JSValue {
        var request = URL(string: address).map { URLRequest(url: $0, timeoutInterval: 30) }
        if let method = Self.string(options, "method") { request?.httpMethod = method.uppercased() }
        if let body = Self.string(options, "body") { request?.httpBody = Data(body.utf8) }
        if let headers = options.forProperty("headers"), headers.isObject, let fields = headers.toDictionary() {
            for (name, value) in fields { request?.setValue("\(value)", forHTTPHeaderField: "\(name)") }
        }
        let asked = request
        return promise {
            guard let asked, ["http", "https"].contains(asked.url?.scheme?.lowercased() ?? "") else {
                return ["ok": false, "status": 0, "text": "", "error": "not an http(s) address"] as [String: Any]
            }
            do {
                let (data, response) = try await URLSession.shared.data(for: asked)
                let http = response as? HTTPURLResponse
                let status = http?.statusCode ?? 0
                var headers: [String: String] = [:]
                for (name, value) in http?.allHeaderFields ?? [:] { headers["\(name)".lowercased()] = "\(value)" }
                return ["ok": (200..<300).contains(status), "status": status,
                        "text": String(decoding: data.prefix(8 << 20), as: UTF8.self), "headers": headers] as [String: Any]
            } catch {
                return ["ok": false, "status": 0, "text": "", "error": error.localizedDescription] as [String: Any]
            }
        }
    }

    /// What the plugin keeps between launches (swiftty.storage), as JSON texts by key.
    private var stored: [String: String] {
        UserDefaults.standard.dictionary(forKey: "pluginStorage." + id) as? [String: String] ?? [:]
    }

    private func store(_ key: String, _ value: String?) {
        var all = stored
        all[key] = value
        UserDefaults.standard.set(all, forKey: "pluginStorage." + id)
    }
}

extension StatusPill.Tint {
    init(name: String?) {
        switch name {
        case "accent": self = .accent
        case "red": self = .red
        case "orange": self = .orange
        case "yellow": self = .yellow
        case "green": self = .green
        case "blue": self = .blue
        case "purple": self = .purple
        default: self = .secondary
        }
    }
}
