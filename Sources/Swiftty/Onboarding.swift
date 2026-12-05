import AppKit
import SwiftUI

/// First-launch welcome: what Swiftty is, in four lines.
struct OnboardingView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss

    var body: some View {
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
                        text: "The prompt shows how a line will run as you type. Pipes and your zsh functions run in zsh; ⌘Return sends any line there.")
                Feature(symbol: "square.stack", title: "Command blocks",
                        text: "Every command gets its own card with selectable output, exit status and timing.")
                Feature(symbol: "server.rack", title: "Local and remote",
                        text: "Tabs on this Mac and on your servers: over ssh, Swiftty can install its small backend there. ⌘⇧T picks the machine.")
                Feature(symbol: "rectangle.inset.filled.on.rectangle", title: "Quick Terminal",
                        text: "Press \(app.settings.hotkey.display) anywhere for a full-screen terminal.")
            }
            .frame(maxWidth: 420, alignment: .leading)

            Button("Get Started") { finish() }
                .buttonStyle(.glassProminent)
                .keyboardShortcut(.defaultAction)
        }
        .padding(36)
        .frame(width: 540)
    }

    private func finish() {
        app.settings.onboardingDone = true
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
