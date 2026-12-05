import AppKit
import SwiftUI

/// A machine's startup file (~/.swifttyrc): what gives its tabs their variables, PATH and
/// aliases. Swiftty reads no other shell's startup files; this is where a zsh or bash
/// setup is brought over once, shown, and saved when the person says so.
@MainActor
@Observable
final class StartupFile: Identifiable {
    enum Phase: Equatable {
        case checking, ready, reading, saving
    }

    nonisolated let id = UUID()
    /// The machine, as the app names machines ("local", "ssh:host") and as people do.
    let machineID: String
    let machineName: String

    private(set) var phase = Phase.checking
    /// Where the file is on its machine.
    private(set) var path = "~/.swifttyrc"
    /// The shell whose setup can be brought over ("zsh", "bash"); nil when the machine has neither.
    private(set) var shell: String?
    /// The file is there already.
    private(set) var exists = false
    /// What the editor shows: the file as it is, or what was just read from the shell.
    var text = ""
    /// Set once the text came from the shell and hasn't been saved.
    private(set) var broughtOver = false
    private(set) var problem: String?

    @ObservationIgnored private let ask: @MainActor (BackendRequest) async -> BackendMessage?
    @ObservationIgnored private var own: BackendConnection?

    /// The startup file of the machine a tab is on.
    init(pane: PaneModel) {
        machineID = pane.machineID
        machineName = pane.machineName
        ask = { [weak pane] in await pane?.ask($0) }
    }

    /// This Mac's startup file, through a backend of its own (before any tab needs to exist).
    init() {
        machineID = HostModel.localId
        machineName = "this Mac"
        let connection = Backend.binary(for: Backend.localPlatform).flatMap { try? BackendConnection(executable: $0.path) { _ in } }
        connection?.send(BackendRequest(op: "init", lang: Backend.language))
        own = connection
        ask = { [weak connection] in await connection?.ask($0) }
    }

    /// True when this Mac has no startup file yet.
    static var missingHere: Bool {
        !FileManager.default.fileExists(atPath: NSHomeDirectory() + "/.swifttyrc")
    }

    func load() async {
        phase = .checking
        let reply = await ask(BackendRequest(op: "rc"))
        if let home = reply?.path { path = home }
        shell = reply?.shell.flatMap { $0.isEmpty ? nil : $0 }
        exists = reply?.out != nil
        text = reply?.out ?? ""
        broughtOver = false
        problem = reply == nil ? "Swiftty's backend on \(machineName) didn't answer." : nil
        phase = .ready
    }

    /// Read what the person's zsh or bash sets up, into the editor. Nothing is saved.
    func bringOver() async {
        guard phase == .ready, let shell else { return }
        phase = .reading
        problem = nil
        let reply = await ask(BackendRequest(op: "import"))
        if let found = reply?.out {
            text = found
            broughtOver = true
        } else {
            problem = "Couldn't read your \(shell) setup: it didn't finish starting."
        }
        phase = .ready
    }

    /// Write the editor's text as the machine's startup file. Open tabs there take it up.
    func save() async -> Bool {
        guard phase == .ready else { return false }
        phase = .saving
        let reply = await ask(BackendRequest(op: "writerc", text: text))
        phase = .ready
        guard reply?.result == "written" else {
            problem = reply?.note?.text ?? "Couldn't save the file."
            return false
        }
        exists = true
        broughtOver = false
        // Lines the backend couldn't use: the file is saved, the person should know.
        problem = reply?.note?.text
        NotificationCenter.default.post(name: .startupFileChanged, object: machineID)
        return problem == nil
    }

    /// Done with the sheet: let go of the backend that was only here for it.
    func close() {
        own?.close()
        own = nil
    }
}

/// The startup file's editor: bring a shell's setup over, look at it, save it.
struct StartupFileView: View {
    @Bindable var file: StartupFile
    /// What the button that leaves without saving says ("Not Now", "Skip").
    var dismissTitle = "Cancel"
    var saveTitle = "Save"
    let done: () -> Void

    private var shortPath: String {
        file.path.hasPrefix(NSHomeDirectory() + "/") && file.machineID == HostModel.localId
            ? "~" + file.path.dropFirst(NSHomeDirectory().count) : "~/.swifttyrc"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: "doc.badge.gearshape")
                    .font(.system(size: 30))
                    .foregroundStyle(.tint)
                    .frame(width: 40)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Your setup on \(file.machineName)").font(.title3.bold())
                    Text("Swiftty is its own shell: it doesn't read .zshrc or .bashrc. What a new tab knows — where programs are, your variables and aliases — comes from \(shortPath).")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if let shell = file.shell {
                HStack(spacing: 10) {
                    Button {
                        Task { await file.bringOver() }
                    } label: {
                        Label(file.exists || file.broughtOver ? "Bring Over from \(shell) Again" : "Bring Over My \(shell) Setup",
                              systemImage: "arrow.down.doc")
                    }
                    .disabled(file.phase != .ready)
                    if file.phase == .reading {
                        ProgressView().controlSize(.small)
                        Text("Starting \(shell) once to see what it sets up…").font(.callout).foregroundStyle(.secondary)
                    } else if file.broughtOver {
                        Label("Read from \(shell). Nothing is saved until you save.", systemImage: "checkmark.circle")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
            }

            TextEditor(text: $file.text)
                .font(.system(size: 12, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(8)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
                .frame(height: 240)
                .overlay(alignment: .topLeading) {
                    if file.text.isEmpty, file.phase == .ready {
                        Text("# export PATH=/opt/homebrew/bin:$PATH\n# export EDITOR=nvim\n# alias ll='ls -alF'")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 13).padding(.vertical, 8)
                            .allowsHitTesting(false)
                    }
                }
                .disabled(file.phase != .ready)

            if let problem = file.problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Lines it understands: export NAME=value, alias name='command', unset NAME, and # comments. Shell functions aren't brought over.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button(dismissTitle) { done() }
                    .keyboardShortcut(.cancelAction)
                Button(saveTitle) {
                    Task { if await file.save() { done() } }
                }
                .buttonStyle(.glassProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(file.phase != .ready || (file.text.isEmpty && !file.exists))
            }
        }
        .task {
            await file.load()
            #if DEBUG
            // SWIFTTY_DEBUG_SETUP=bring|save: press Bring Over after a moment; "save" then saves too.
            if let mode = ProcessInfo.processInfo.environment["SWIFTTY_DEBUG_SETUP"] {
                try? await Task.sleep(for: .seconds(1))
                await file.bringOver()
                FileHandle.standardError.write(Data("SETUP shell=\(file.shell ?? "-") exists=\(file.exists) lines=\(file.text.split(separator: "\n").count) problem=\(file.problem ?? "-")\n".utf8))
                guard mode == "save" else { return }
                try? await Task.sleep(for: .seconds(4))
                let saved = await file.save()
                FileHandle.standardError.write(Data("SETUP saved=\(saved) problem=\(file.problem ?? "-")\n".utf8))
                if saved { done() }
            }
            #endif
        }
    }
}

/// The startup file as a sheet of its own (Shell › Startup File…, or offered once to
/// someone who used Swiftty before it had one).
struct StartupFileSheet: View {
    let file: StartupFile
    var dismissTitle = "Cancel"
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        StartupFileView(file: file, dismissTitle: dismissTitle) {
            file.close()
            dismiss()
        }
        .padding(24)
        .frame(width: 580)
    }
}

extension Notification.Name {
    /// Shell › Startup File…: the key window shows the startup file of its selected tab's machine.
    static let showStartupFile = Notification.Name("SwifttyShowStartupFile")
}
