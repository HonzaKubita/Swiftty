import SwiftUI

/// The fields and buttons for a host the person names themselves: where to connect, and a
/// password when that is all they have for it. From here the host is added to Swiftty's
/// list (written into the ssh config, with a key of its own when there was a password) or
/// connected to once, with nothing added. It is the rows of a form's section.
struct NewHostForm: View {
    enum Purpose {
        /// Adding to the list is what the sheet is for; connecting once is beside it.
        case adding
        /// A tab on the host is what the sheet is for; adding it to the list is beside it,
        /// and opens the tab too.
        case connecting
    }

    let purpose: Purpose
    /// The window a tab opens in. Nil in Settings, where there is none.
    var window: WindowState?
    /// The pane `ssh host` was typed in, where the ssh program can be run instead.
    var pane: PaneModel?

    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var connectTo: String
    @State private var name = ""
    @State private var password = ""
    @State private var error: String?
    /// What is under way. It runs as the form's task, so it ends with the sheet.
    @State private var request: Request?
    /// The host key ssh wants the person's word on, before `request` can be made again with it.
    @State private var question: Question?

    init(purpose: Purpose, connectTo: String = "", window: WindowState? = nil, pane: PaneModel? = nil) {
        self.purpose = purpose
        self.window = window
        self.pane = pane
        _connectTo = State(initialValue: connectTo)
    }

    enum Action { case add, visit }

    struct Request: Equatable {
        var action: Action
        var approved: HostKey?
        /// (Every request is its own: the same one made again runs again.)
        var token = UUID()
    }

    struct Question {
        var action: Action
        var key: HostKey
    }

    private var destination: String { connectTo.trimmingCharacters(in: .whitespaces) }

    /// The new host as typed so far, when it is one.
    private var typed: SSHConfig.NewHost? { try? SSHConfig.NewHost(connectTo: connectTo, name: name) }

    /// What was typed is a name the ssh config has: there is nothing to set up, ssh signs
    /// in with what the config says.
    private var isInConfig: Bool { isListed || app.unlistedHosts.contains { $0.alias == destination } }
    private var isListed: Bool { app.host(HostModel.id(of: destination)) != nil }

    var body: some View {
        TextField("Connect to", text: $connectTo, prompt: Text("you@devbox or you@devbox:2222"))
        if isInConfig {
            Label("“\(destination)” is in your ssh config: ssh signs in with what it says there.", systemImage: "checkmark.circle")
                .foregroundStyle(.secondary)
        } else {
            if purpose == .adding {
                TextField("Name", text: $name, prompt: Text(typed?.alias ?? "devbox"))
            }
            SecureField("Password", text: $password, prompt: Text("Only for a host you have no key for"))
        }
        HStack {
            if let pane, request == nil {
                Button { useSSH(in: pane) } label: { keyed("Use ssh Here", keys: ["shift", "return"]) }
                    .keyboardShortcut(.return, modifiers: .shift)
                    .help("Run the ssh program in this tab instead, as ⇧Return on the command line does")
            }
            if let request {
                ProgressView().controlSize(.small)
                Text(status(of: request)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            switch purpose {
            case .adding:
                if window != nil {
                    Button("Connect Once") { request = Request(action: .visit) }
                }
                Button("Add Host") { request = Request(action: .add) }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
            case .connecting:
                if !isListed {
                    Button("Add and Connect") { request = Request(action: .add) }
                        .help("Also keep the host: it goes on your list and into your ssh config, with a key of its own when you gave a password")
                }
                Button { request = Request(action: .visit) } label: { keyed("Connect", keys: ["return"]) }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .disabled(request != nil || destination.isEmpty)
        .task(id: request) {
            guard let request else { return }
            await perform(request)
            if self.request == request { self.request = nil }
        }
        .confirmationDialog("Trust \(typed?.hostName ?? "this host")?", isPresented: asking, titleVisibility: .visible, presenting: question) { question in
            Button("Trust and Continue") { request = Request(action: question.action, approved: question.key) }
            Button("Cancel", role: .cancel) {}
        } message: { question in
            Text("This Mac has not connected to it before. Its \(question.key.kind) key fingerprint is\n\(question.key.fingerprint)\nIf whoever runs the server gave you its fingerprint, it should be this one.")
        }
        if let error {
            Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red).font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var asking: Binding<Bool> {
        Binding(get: { question != nil }, set: { if !$0 { question = nil } })
    }

    /// A button's label with the keys that press it, as symbols after its title.
    private func keyed(_ title: LocalizedStringKey, keys: [String]) -> some View {
        HStack(spacing: 6) {
            Text(title)
            HStack(spacing: 1) {
                ForEach(keys, id: \.self) { Image(systemName: $0) }
            }
            .font(.caption.weight(.semibold))
            .opacity(0.6)
        }
    }

    private func status(of request: Request) -> String {
        let host = typed?.hostName ?? "the host"
        switch request.action {
        case .add: return password.isEmpty || isInConfig ? "Adding \(host)…" : "Setting up a key on \(host)…"
        case .visit: return password.isEmpty || isInConfig ? "Opening a tab on \(host)…" : "Signing in to \(host)…"
        }
    }

    private func useSSH(in pane: PaneModel) {
        do {
            pane.runSSH(to: try SSHConfig.NewHost(connectTo: connectTo, name: "ssh").destination)
            dismiss()
        } catch {
            self.error = error.message
        }
    }

    private func perform(_ request: Request) async {
        error = nil
        do {
            switch request.action {
            case .add:
                let listed = try await add(approved: request.approved)
                // (Where a tab was asked for, the new host's tab opens too.)
                if purpose == .connecting, let host = app.host(HostModel.id(of: listed)) { window?.newTab(on: host) }
            case .visit:
                let host = try await app.visit(connectTo: connectTo, password: isInConfig ? "" : password, approved: request.approved)
                window?.newTab(on: host)
            }
            dismiss()
        } catch {
            switch error {
            case .unknownHost(let key): question = Question(action: request.action, key: key)
            case .failed(let message): self.error = message
            }
        }
    }

    /// Put the host on Swiftty's list: one the ssh config names as it is, a new one by
    /// writing its entry (with a key of its own when there is a password).
    /// - Returns: the name it is listed by.
    private func add(approved: HostKey?) async throws(PasswordSignIn.Failure) -> String {
        if isInConfig || password.isEmpty {
            do {
                if isInConfig {
                    try app.addHost(destination)
                    return destination
                }
                return try app.addNewHost(connectTo: connectTo, name: name)
            } catch {
                throw .failed(error.message)
            }
        }
        return try await app.addNewHost(connectTo: connectTo, name: name, password: password, approved: approved)
    }
}

/// Add a machine to open tabs on: a new one, or one the ssh config names already.
struct AddHostSheet: View {
    /// The window a visit opens its tab in. Nil in Settings, where there is none.
    var window: WindowState?
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Add Host", systemImage: "server.rack").font(.title2.weight(.semibold))
            Text("Swiftty offers the hosts you add here. Every one of them is an entry in your ssh config, so tabs on it connect with your keys and settings.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            // The form is as tall as what is in it, up to a height it scrolls in (for an ssh
            // config with many hosts).
            form
                .frame(maxHeight: 520)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(24)
        .frame(width: 500)
        .onAppear { app.refreshHosts() }
    }

    private var form: some View {
        Form {
            // (First, so that it stays in sight above a long list.)
            Section {
                NewHostForm(purpose: .adding, window: window)
            } header: {
                Text("A New Host")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("**Add Host** writes the host into your ssh config (**~/.ssh/\(SSHConfig.ownFileName)**). With a password, Swiftty first makes a key for the host and installs it there, so ssh never asks for the password again.")
                    if window != nil {
                        Text("**Connect Once** opens a tab there and adds nothing.")
                    }
                }
            }
            if !app.unlistedHosts.isEmpty {
                Section {
                    ForEach(app.unlistedHosts, id: \.alias) { entry in
                        LabeledContent {
                            Button("Add") { add(entry.alias) }
                        } label: {
                            Text(entry.alias)
                            if let address = entry.address, address != entry.alias { Text(address) }
                        }
                    }
                } header: {
                    Text("From Your ssh Config")
                } footer: {
                    if let error {
                        Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                    }
                }
            }
        }
        .sheetForm()
    }

    /// A host from the ssh config goes on the list, and leaves this one. The sheet stays,
    /// for the next one.
    private func add(_ alias: String) {
        do {
            try withAnimation(.snappy) { try app.addHost(alias) }
            error = nil
        } catch {
            self.error = (error as? HostError)?.message ?? error.localizedDescription
        }
    }
}

/// Connect to a host in a tab of its own, whether or not it is on Swiftty's list: what
/// `ssh host` on the command line, Connect Once… in the Hosts menu and the host picker's
/// last row open. It walks through what connecting takes: where to, a password when there
/// is no key, the server's fingerprint when this Mac has not seen it, and then the tab.
struct ConnectSheet: View {
    let window: WindowState
    let request: ConnectRequest
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Connect to a Host", systemImage: "network").font(.title2.weight(.semibold))
            Group {
                if request.pane != nil {
                    Text("Swiftty can open this host in a tab of its own, with its prompt, blocks and completion there. **Use ssh Here** runs the ssh program in this tab instead.")
                } else {
                    Text("A tab on a host that needn't be in your list. With a password, Swiftty signs in for you; without one, ssh signs in with your keys, or asks in the tab.")
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            Form {
                Section {
                    NewHostForm(purpose: .connecting, connectTo: request.connectTo, window: window, pane: request.pane)
                }
            }
            .sheetForm()
            .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(24)
        .frame(width: 500)
        .onAppear { app.refreshHosts() }
    }
}

private extension View {
    /// A grouped form as part of a sheet: on the sheet's own background, not on a panel of its own.
    func sheetForm() -> some View {
        formStyle(.grouped).scrollContentBackground(.hidden)
    }
}
