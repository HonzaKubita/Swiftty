import Foundation
import os

// What the app and swiftty-backend say to each other (see backend/main.go).

/// How a line will run, worked out by the backend on the machine it runs on.
struct ShellPlan: Decodable, Sendable, Equatable {
    /// "empty", "run", "builtin", "assign", "shell", "notFound" or "incomplete".
    var action = "empty"
    var path: String?
    var name: String?
    var message: String?
    var argc = 0
    var alias: String?
    var globbed: Int?
    var names: [String]?
    var spans: [Span] = []
    /// Every program with this name on the PATH, and which one will run (⌥Tab moves on).
    var choices: [String]?

    /// The line is `ssh host`, which Swiftty connects to in a tab of its own: ⇧Return runs
    /// the ssh program in this tab instead.
    var offersProgram: Bool { action == "builtin" && name == "ssh" }
    var choice = 0

    /// A stretch of the typed text (UTF-16), for coloring it in the prompt.
    struct Span: Decodable, Sendable, Equatable {
        var loc: Int
        var len: Int
        var kind: String
    }
}

/// What the backend has to say about a command it handled itself.
struct BackendNote: Decodable, Sendable, Equatable {
    var kind: String
    var text: String
    var error: Bool
}

struct BackendEntry: Decodable, Sendable {
    var n: String
    var d: Bool
    var x: Bool
}

struct BackendRequest: Encodable, Sendable {
    var op: String
    var id: Int?
    var text: String?
    var shell: Bool?
    var argv: [String]?
    var cols: Int?
    var rows: Int?
    var xpx: Int?
    var ypx: Int?
    var dir: String?
    var prefix: String?
    var limit: Int?
    var dirs: [String]?
    var script: String?
    var name: String?
    var value: String?
    var cwd: String?
    var lang: String?
    var signal: String?
    var path: String?
    var offset: Int64?
    /// `move`: the number of the tab the running program goes to.
    var tab: UInt32?
    /// `dial`: the port to connect to, from the backend's machine.
    var host: String?
    var port: Int?
    /// `init`: the tab is on the machine the app runs on (where `ssh host` can become a tab on that host).
    var local: Bool?
    /// `run`: the line's command is the program of that name, though the name means
    /// something of Swiftty's own first.
    var program: Bool?
}

/// How a line on the command line is to run.
enum LineRun: Sendable {
    /// As its plan says (Return).
    case planned
    /// In the person's shell (⌘Return).
    case inShell
    /// As the program its command names, where the name is Swiftty's own command first
    /// (⇧Return on `ssh host`).
    case asProgram
}

struct BackendMessage: Decodable, Sendable {
    var re: Int?
    var ev: String?
    var plan: ShellPlan?
    var result: String?
    var note: BackendNote?
    var viaShell: Bool?
    var entries: [BackendEntry]?
    var names: [String]?
    var out: String?
    var cwd: String?
    var home: String?
    var shell: String?
    var env: [String: String]?
    var lastExit: Int32?
    var code: Int32?
    var path: String?
    var size: Int64?
    /// With the result "exit": the backend is to be removed from the machine as the tab closes.
    var removeBackend: Bool?
    /// A stretch of a file's bytes (it comes in a frame of its own, not as JSON).
    var bytes: Data?
}

extension Logger {
    /// One of Swiftty's logs in Console, by what it is about ("backend", "plugins").
    static func swiftty(_ category: String) -> Logger {
        Logger(subsystem: Bundle.main.bundleIdentifier ?? "io.github.honzakubita.Swiftty", category: category)
    }
}

extension Notification.Name {
    /// A machine's startup file (~/.swifttyrc) was saved; the object is the machine ("local", "ssh:host").
    static let startupFileChanged = Notification.Name("SwifttyStartupFileChanged")
}

enum Backend {
    /// The protocol's version: the backend is installed on servers under this name.
    static let version = "3"
    static let magic = Data("\u{0}SWIFTTY-BACKEND \(version)\n".utf8)

    #if arch(arm64)
    static let localPlatform = "darwin-arm64"
    #else
    static let localPlatform = "darwin-amd64"
    #endif

    /// What goes wrong between the app and a backend, in Console.
    static let log = Logger.swiftty("backend")

    /// The backend built for a platform ("linux-amd64"), from the app's resources.
    static func binary(for platform: String) -> URL? {
        folders.map { $0.appendingPathComponent("swiftty-backend-" + platform) }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Where the app carries its backends: the Mac builds are helpers (signed code), the
    /// Linux ones are resources.
    private static var bundled: [URL] {
        var folders = [Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers")]
        if let resources = Bundle.main.resourceURL { folders.append(resources.appendingPathComponent("backend")) }
        return folders
    }

    #if DEBUG
    /// The folders a backend is looked for in, in order. Development builds also look
    /// outside the app: first in the folder SWIFTTY_BACKEND_DIR names, and last in the
    /// source tree, for what scripts/build-backend.sh made (`swift test` has no app
    /// around it).
    private static var folders: [URL] {
        let named = ProcessInfo.processInfo.environment["SWIFTTY_BACKEND_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        let built = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("build/backend")
        return (named.map { [$0] } ?? []) + bundled + [built]
    }
    #else
    /// The folders a backend is looked for in, in order. What is found is run on this
    /// Mac and copied to servers, so a shipped app looks nowhere but inside itself.
    private static var folders: [URL] { bundled }
    #endif

    /// The platform name for what `uname -s` and `uname -m` print, when Swiftty has a backend for it.
    static func platform(system: String, machine: String) -> String? {
        let os: String
        switch system.lowercased() {
        case "linux": os = "linux"
        case "darwin": os = "darwin"
        default: return nil
        }
        switch machine.lowercased() {
        case "x86_64", "amd64": return os + "-amd64"
        case "aarch64", "arm64": return os + "-arm64"
        default: return nil
        }
    }

    /// A locale for programs when the app has none set: one the system really has.
    static var language: String {
        let locale = Locale.current
        let wanted = "\(locale.language.languageCode?.identifier ?? "en")_\(locale.region?.identifier ?? "US").UTF-8"
        return FileManager.default.fileExists(atPath: "/usr/share/locale/" + wanted) ? wanted : "en_US.UTF-8"
    }
}
