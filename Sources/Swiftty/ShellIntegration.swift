import Foundation
import RexKit

/// Builds the options Swiftty passes to Rex when it creates a shell.
///
/// The shell may run on another machine, so instead of pointing at files on
/// this Mac, the shell starts through a small `sh` launcher that writes the
/// integration scripts on whichever machine it runs on, then starts the
/// user's own shell (zsh or bash) with them loaded.
enum ShellIntegration {
    private static func resource(_ path: String) -> String {
        guard let base = Bundle.module.url(forResource: "ShellIntegration", withExtension: nil),
              let data = FileManager.default.contents(atPath: base.appendingPathComponent(path).path)
        else {
            NSLog("Swiftty: shell integration resource missing: \(path)")
            return ""
        }
        return data.base64EncodedString()
    }

    private static let zsh = resource("swiftty.zsh")
    private static let zshenv = resource("zsh/.zshenv")
    private static let bash = resource("bash/swiftty.bash")

    /// `sh` that writes the integration files and the plugins' probes on the machine it
    /// runs on, leaving their folder in `$d`.
    private static func installer(probes: [ShellProbe]) -> String {
        let report = Data(ShellReport.script(probes: probes).utf8).base64EncodedString()
        return """
        d="${XDG_CACHE_HOME:-$HOME/.cache}/swiftty/shell"
        mkdir -p "$d/zsh" "$d/bash" 2>/dev/null
        dec() { base64 -d 2>/dev/null || base64 -D; }
        printf %s '\(zsh)' | dec > "$d/swiftty.zsh"
        printf %s '\(zshenv)' | dec > "$d/zsh/.zshenv"
        printf %s '\(bash)' | dec > "$d/bash/swiftty.bash"
        printf %s '\(report)' | dec > "$d/report.sh"

        """
    }

    /// The launcher script: installs the integration, then starts the user's shell with it.
    static func launcher(probes: [ShellProbe]) -> String {
        installer(probes: probes) + """
        s="$SHELL"
        if [ -z "$s" ]; then
          s=$(dscl . -read "/Users/$(id -un)" UserShell 2>/dev/null | awk '{print $2}')
          [ -z "$s" ] && s=$(getent passwd "$(id -un)" 2>/dev/null | cut -d: -f7)
          [ -z "$s" ] && s=/bin/sh
        fi
        export SWIFTTY_INTEGRATION_DIR="$d"
        case "$s" in
          */zsh)
            if [ -n "${ZDOTDIR+x}" ]; then export SWIFTTY_ORIG_ZDOTDIR="$ZDOTDIR"; fi
            export ZDOTDIR="$d/zsh"
            exec "$s" -l ;;
          */bash)
            exec "$s" --rcfile "$d/bash/swiftty.bash" -i ;;
          *)
            exec "$s" -l ;;
        esac
        """
    }

    /// Writes the current integration files on this Mac, for shells Swiftty didn't start.
    static func installLocally(probes: [ShellProbe]) async {
        let script = installer(probes: probes)
        await Task.detached(priority: .userInitiated) {
            _ = Subprocess.run("/bin/sh", ["-c", script])
        }.value
    }

    /// A line that loads the integration into a shell that is already running: one Rex
    /// started itself, as it does for every shell it brings back after a restart.
    /// Nil for shells Swiftty has no integration for.
    static func adoptLine(shell: String) -> String? {
        let dir = #"SWIFTTY_INTEGRATION_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/swiftty/shell""#
        let file: String
        switch shell {
        case "zsh": file = "swiftty.zsh"
        case "bash": file = "bash/swiftty.bash"
        default: return nil
        }
        // The leading space keeps it out of the history where the shell is set up for that.
        return #" \#(dir) SWIFTTY_ADOPT=1; [ -r "$SWIFTTY_INTEGRATION_DIR/\#(file)" ] && . "$SWIFTTY_INTEGRATION_DIR/\#(file)""#
    }

    /// Options for `com.superlogical.terminal.shell`.
    @MainActor
    static func shellOptions(cwd: String?) -> JSONValue {
        var options: [String: JSONValue] = [
            "shell": "none",
            "command": ["/bin/sh", "-c", .string(launcher(probes: PluginRegistry.shared.probes))],
        ]
        if let cwd, !cwd.isEmpty { options["cwd"] = .string(cwd) }
        return .object(options)
    }
}
