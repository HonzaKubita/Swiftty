import AppKit
import SwiftUI

/// What changed in each version of Swiftty, from RELEASE_NOTES.md (which the app carries).
/// A version's notes are shown once after updating to it, and any time under Help › What's New.
struct ReleaseNotes: Equatable {
    struct Version: Equatable, Identifiable {
        /// "0.4.0"
        var number: String
        /// Its notes, as Markdown.
        var text: String
        var id: String { number }
    }

    /// Newest first, as the file has them.
    var versions: [Version] = []

    /// The version of the app that is running; empty when it isn't running from an app bundle.
    static var current: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }

    /// The notes the app carries; empty when it carries none.
    static let carried: ReleaseNotes = {
        var files: [URL] = []
        if let resources = Bundle.main.resourceURL { files.append(resources.appendingPathComponent("RELEASE_NOTES.md")) }
        #if DEBUG
        // Running from the source tree.
        files.append(URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("RELEASE_NOTES.md"))
        #endif
        for file in files {
            if let text = try? String(contentsOf: file, encoding: .utf8) { return ReleaseNotes(markdown: text) }
        }
        return ReleaseNotes()
    }()

    init() {}

    /// Each "## 1.2.3" heading starts a version; what is above the first one is about the file
    /// itself. Notes under a heading that is no number ("Unreleased") wait for their version.
    init(markdown: String) {
        var open: Version?
        func close() {
            guard var version = open else { return }
            version.text = version.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !version.text.isEmpty { versions.append(version) }
        }
        for line in markdown.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            if line.hasPrefix("## ") {
                close()
                var number = line.dropFirst(3).trimmingCharacters(in: .whitespaces)
                if number.hasPrefix("v") { number.removeFirst() }
                open = number.first?.isNumber == true ? Version(number: number, text: "") : nil
            } else {
                open?.text += line + "\n"
            }
        }
        close()
    }

    func version(_ number: String) -> Version? { versions.first { $0.number == number } }

    /// The notes to show someone who last saw `seen` and now runs `current`: this version's,
    /// when it has any and they haven't been shown. Nothing for a first launch.
    func unseen(current: String, seen: String?) -> Version? {
        guard let seen, seen != current else { return nil }
        return version(current)
    }
}

/// What's new: this version's notes, and the earlier ones on request. A sheet on the first
/// window after an update; a window of its own from the Help menu.
struct WhatsNewView: View {
    let notes: ReleaseNotes
    /// The version to open on.
    let version: String
    @Environment(\.dismiss) private var dismiss
    @State private var showingEarlier = false

    private var shown: ReleaseNotes.Version? { notes.version(version) ?? notes.versions.first }
    private var earlier: [ReleaseNotes.Version] { notes.versions.filter { $0.number != shown?.number } }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 52, height: 52)
                VStack(alignment: .leading, spacing: 2) {
                    Text("What's New in Swiftty")
                        .font(.system(size: 22, weight: .bold, design: .rounded))
                    Text(shown.map { "Version \($0.number)" } ?? "No notes came with this version")
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 28)
            .padding(.top, 24)
            .padding(.bottom, 14)
            Divider()
            MarkdownPage(text: page)
            Divider()
            HStack {
                if !earlier.isEmpty {
                    Toggle("Earlier versions", isOn: $showingEarlier)
                        .toggleStyle(.checkbox)
                }
                Spacer()
                Button("Continue") { dismiss() }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
        .frame(width: 600, height: 560)
    }

    /// The notes as one Markdown text.
    private var page: String {
        var text = shown?.text ?? ""
        if showingEarlier {
            for version in earlier { text += "\n\n---\n\n## Version \(version.number)\n\n" + version.text }
        }
        return text
    }
}
