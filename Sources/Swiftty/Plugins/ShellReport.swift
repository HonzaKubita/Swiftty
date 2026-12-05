import Foundation

/// Runs the plugins' probes for a tab: after every command, Swiftty runs them itself in
/// one `sh`, in the tab's folder and with its environment, and reads what they print as
///
///     key US value RS key US value RS …
enum ShellReport {
    /// `sh` code that runs each probe in order and prints the results.
    static func script(probes: [ShellProbe]) -> String {
        var out = ""
        var calls = ""
        for (i, probe) in probes.enumerated() {
            let key = probe.key.filter { $0.isLetter || $0.isNumber || $0 == "." || $0 == "_" || $0 == "-" }
            out += "_swiftty_probe_\(i)() {\n\(probe.script)\n}\n"
            calls += "printf '%s\\037' '\(key)'; _swiftty_probe_\(i) 2>/dev/null; printf '\\036'\n"
        }
        return out + calls + "true\n"
    }

    static func decode(_ data: Data) -> [String: String] {
        var values: [String: String] = [:]
        for record in data.split(separator: 0x1e) {
            guard let sep = record.firstIndex(of: 0x1f) else { continue }
            let key = String(decoding: record[record.startIndex..<sep], as: UTF8.self)
            let value = String(decoding: record[record.index(after: sep)...], as: UTF8.self)
            values[key] = value.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return values
    }

    /// Run the probes in `cwd` with `environment` and return what each printed.
    static func run(probes: [ShellProbe], cwd: String, environment: [String: String]? = nil) async -> [String: String] {
        guard !probes.isEmpty else { return [:] }
        let script = script(probes: probes)
        return await Task.detached(priority: .userInitiated) {
            decode(Data((Subprocess.run("/bin/sh", ["-c", script], cwd: cwd, environment: environment) ?? "").utf8))
        }.value
    }
}
