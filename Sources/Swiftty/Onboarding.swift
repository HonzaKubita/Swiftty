import AppKit
import SwiftUI

/// The welcome: what Swiftty is, in a few lines, then bringing the person's zsh or bash
/// setup over to Swiftty's own startup file. A sheet on the first window at the first
/// launch; a window of its own from the Help menu.
struct OnboardingView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var settingUp = false
    @State private var startupFile: StartupFile?

    var body: some View {
        ZStack {
            if settingUp, let startupFile {
                StartupFileView(file: startupFile, dismissTitle: "Skip", saveTitle: "Save and Start") { finish() }
                    .padding(28)
                    .frame(width: 580)
            } else {
                welcome
            }
        }
        // Closed by something other than its own buttons (as a window, its close button):
        // the backend that was here for the startup file goes, and the next time starts over.
        .onDisappear {
            startupFile?.close()
            startupFile = nil
            settingUp = false
        }
    }

    private var welcome: some View {
        VStack(spacing: 22) {
            VStack(spacing: 10) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 96, height: 96)
                    .shadow(color: .black.opacity(0.2), radius: 10, y: 5)
                Text("Welcome to Swiftty")
                    .font(.system(size: 26, weight: .bold, design: .rounded))
                Text("A native Mac terminal that is its own shell, with a real text-field prompt and command blocks.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            VStack(alignment: .leading, spacing: 14) {
                Feature(symbol: "character.cursor.ibeam", title: "A prompt that edits like a Mac",
                        text: "Selection, ⌥/⌘ navigation, undo, and completions that open as you type.")
                Feature(symbol: "play.circle", title: "Swiftty runs your commands itself",
                        text: "The prompt shows how a line will run as you type. No zsh or bash sits behind a tab; only a line that needs one (a pipe, a loop) is handed to it.")
                Feature(symbol: "square.stack", title: "Command blocks",
                        text: "Every command gets its own card with selectable output, exit status and timing.")
                Feature(symbol: "server.rack", title: "Local and remote",
                        text: "Tabs on this Mac and on your servers: over ssh, Swiftty can install its small backend there. ⌘⇧T picks the machine.")
                Feature(symbol: "rectangle.inset.filled.on.rectangle", title: "Quick Terminal",
                        text: "Press \(app.settings.hotkey.display) anywhere for a full-screen terminal.")
            }
            .frame(maxWidth: 420, alignment: .leading)

            Button("Continue") {
                startupFile = StartupFile()
                withAnimation(.snappy) { settingUp = true }
            }
                .buttonStyle(.glassProminent)
                .keyboardShortcut(.defaultAction)
        }
        .padding(36)
        .frame(width: 540)
    }

    private func finish() {
        app.settings.onboardingDone = true
        app.settings.startupFileOffered = true
        // Someone new has nothing to catch up on.
        app.settings.notesSeenFor = ReleaseNotes.current
        startupFile?.close()
        dismiss()
    }
}

private struct Feature: View {
    let symbol: String
    let title: String
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: symbol)
                .font(.title3)
                .foregroundStyle(.tint)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
