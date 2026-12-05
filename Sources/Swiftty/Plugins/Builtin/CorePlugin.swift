import Foundation

/// The basics every tab gets: the folder and exit-status pills, and completion for
/// Swiftty's own commands.
struct CorePlugin: SwifttyPlugin {
    static let id = "core"
    var id: String { Self.id }
    let name = "Shell"
    let summary = "Folder and exit status pills, completion for cd and other built-ins."
    let symbol = "terminal"

    let commands = [
        CommandSpec("cd", "Change folder", arguments: [.directories],
                    hints: [.init("folder", "Where to go; - goes back, nothing goes home", optional: true)]),
        CommandSpec("export", "Set variables for this tab", arguments: [],
                    hints: [.init("NAME=value", "A variable to set; nothing lists them all", optional: true, repeats: true)]),
        CommandSpec("unset", "Remove variables from this tab", arguments: [],
                    hints: [.init("NAME", "A variable to remove", repeats: true)]),
        CommandSpec("pushd", "Change folder, remembering this one", arguments: [.directories]),
        CommandSpec("rmdir", "Remove empty folders", arguments: [.directories]),
        CommandSpec("mkdir", "Make folders", options: [.init("-p", summary: "Make parent folders too")],
                    arguments: [.directories], hints: [.init("folder", "The folder to make", repeats: true)]),
    ]

    func pills(for shell: ShellSnapshot) -> [StatusPill] {
        var pills: [StatusPill] = []
        if !shell.cwd.isEmpty {
            pills.append(StatusPill(id: "core.cwd", symbol: "folder", text: shell.abbreviated(shell.cwd), help: shell.cwd))
        }
        if let code = shell.lastExitCode, code != 0 {
            pills.append(StatusPill(id: "core.exit", symbol: "xmark.circle", text: "exit \(code)", tint: .red,
                                    help: "The last command failed with exit code \(code)"))
        }
        return pills
    }
}
