import MeatboxCore
import SwiftUI

struct ConnectionView: View {
    let workspace: MacWorkspace

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "tray").font(.largeTitle)
            Text(workspace.health?.app ?? MeatboxRuntime.appName).font(.title2.bold())
            if let health = workspace.health {
                Text("Schema \(health.schemaVersion)")
            }
            Text(verbatim: workspace.health?.endpoint ?? MeatboxRuntime.defaultEndpoint)
                .foregroundStyle(.secondary).textSelection(.enabled)
            ConnectionStatus(workspace: workspace)
            Button("Settings / Pairing") { workspace.coordinator?.settings() }
        }.padding().frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct ConnectionStatus: View {
    let workspace: MacWorkspace

    var body: some View {
        HStack {
            if workspace.preview {
                Label("Preview", systemImage: "eye")
            } else {
                Label(workspace.connection, systemImage: workspace.connection == "Connected"
                    ? "checkmark.circle" : "wifi.slash")
            }
            Button("Refresh", systemImage: "arrow.clockwise") {
                Task { await workspace.refreshManually() }
            }.labelStyle(.iconOnly).help("Refresh")
        }
    }
}

struct MacSettingsView: View {
    let workspace: MacWorkspace
    @AppStorage("hideSurround") private var hidden = false
    @State private var pairing = false
    @State private var revoking = false
    @State private var problem: String?

    var body: some View {
        Form {
            Section("Inbox") {
                ConnectionStatus(workspace: workspace)
                if let current = workspace.current {
                    Text(current.endpoint.absoluteString).textSelection(.enabled)
                }
                if !workspace.accounts.isEmpty {
                    Picker("Account", selection: Binding(
                        get: { workspace.current?.id },
                        set: { id in
                            if let id {
                                switchAccount(id)
                            }
                        }
                    )) {
                        if workspace.current == nil {
                            Text("Choose").tag(AccountId?.none)
                        }
                        ForEach(workspace.accounts) { Text($0.name).tag(Optional($0.id)) }
                    }
                }
                if workspace.current != nil {
                    Button("Revoke on This Mac…", role: .destructive) { revoking = true }
                }
                Button("Pair Account…") { pairing = true }
                if let problem {
                    Text(problem).foregroundStyle(.red)
                }
            }.disabled(workspace.switching || workspace.preview)
            Section("Local Service") { helperControls }
            Section("Access") {
                Toggle("Hide camera surround", isOn: $hidden)
                    .onChange(of: hidden) { workspace.coordinator?.updateAttention() }
                let shortcut = workspace.shortcut
                Picker("Compact panel", selection: Binding(
                    get: { shortcut.letter }, set: { shortcut.register($0) }
                )) {
                    Text("⌥⌘I").tag("I")
                    Text("⌥⌘M").tag("M")
                }
                if shortcut.conflict {
                    Label(
                        "Shortcut unavailable. Choose another.",
                        systemImage: "exclamationmark.triangle"
                    )
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 470, height: 540)
        .sheet(isPresented: $pairing) {
            PairingView(workspace: workspace).onDisappear { workspace.pairingLink = "" }
        }
        .onChange(of: workspace.pairingLink, initial: true) {
            if !workspace.pairingLink.isEmpty {
                pairing = true
            }
        }
        .alert("Remove this account and its local drafts?", isPresented: $revoking) {
            Button("Remove", role: .destructive) {
                Task {
                    do { try await workspace.revoke() } catch {
                        problem = error.localizedDescription
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    @ViewBuilder private var helperControls: some View {
        @Bindable var helper = workspace.helper
        Toggle("Allow LAN and Tailnet connections", isOn: $helper.network)
            .disabled(helper.running)
        Text(helper.network ? "0.0.0.0:7420" : "127.0.0.1:7420").monospacedDigit()
        Button(helper.running ? "Stop Service" : "Start Service") {
            if helper.running {
                helper.stop()
            } else {
                helper.start()
            }
            Task { await workspace.refresh() }
        }
        if let problem = helper.problem {
            Text(problem).foregroundStyle(.red)
        }
    }

    private func switchAccount(_ id: AccountId) {
        guard let account = workspace.accounts.first(where: { $0.id == id }) else { return }
        Task {
            do {
                try await workspace.activate(account)
                await workspace.refresh()
            } catch { problem = error.localizedDescription }
        }
    }
}

private struct PairingView: View {
    let workspace: MacWorkspace
    @Environment(\.dismiss) private var dismiss
    @State private var endpoint = MeatboxRuntime.defaultEndpoint
    @State private var input = ""
    @State private var shortCode = false
    @State private var offer: PairingOffer?
    @State private var problem: String?
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Pair Account").font(.title2.bold())
            if let offer {
                Text(offer.accountDisplayName).font(.headline)
                Text(offer.publicUrl.absoluteString)
                Text(offer.allowedOperations.joined(separator: ", "))
                Text(offer.publicKeyEd25519).font(.caption.monospaced()).textSelection(.enabled)
            } else {
                TextField("Service URL", text: $endpoint)
                Picker("Pair with", selection: $shortCode) {
                    Text("Link or token").tag(false)
                    Text("Short code").tag(true)
                }.pickerStyle(.segmented)
                SecureField(shortCode ? "Short code" : "Pairing link or token", text: $input)
                    .onChange(of: input) { parseLink() }
            }
            if let problem {
                Text(problem).foregroundStyle(.red)
            }
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(offer == nil ? "Inspect" : "Join") { Task { await pair() } }
                    .disabled(input.isEmpty).keyboardShortcut(.defaultAction)
            }
        }
        .padding(24).frame(width: 440).disabled(busy)
        .onChange(of: workspace.pairingLink, initial: true) { receive(workspace.pairingLink) }
    }

    private func receive(_ link: String) {
        guard !link.isEmpty else { return }
        offer = nil
        problem = nil
        input = link
    }

    private func parseLink() {
        guard let link = URLComponents(string: input), link.scheme == "meatbox",
              link.host == "pair",
              let url = link.queryItems?.first(where: { $0.name == "url" })?.value,
              let token = link.queryItems?.first(where: { $0.name == "token" })?.value
        else { return }
        endpoint = url
        input = token
        shortCode = false
    }

    private func pair() async {
        busy = true
        defer { busy = false }
        do {
            guard let url = URL(string: endpoint) else { throw URLError(.badURL) }
            let transport = try HTTPInboxTransport(endpoint: url)
            let code: PairingCode = shortCode ? .shortCode(input) : .token(input)
            if let offer {
                let pair = try await transport.exchange(code, deviceName: "Meatbox for Mac")
                guard pair.accountId == offer.accountId,
                      pair.publicKeyEd25519 == offer.publicKeyEd25519
                else {
                    throw InboxError.wrongAccount
                }
                try await workspace.join(pair, endpoint: url)
                dismiss()
            } else {
                offer = try await transport.inspect(code)
                problem = nil
            }
        } catch { problem = "Pairing failed. Check the service address and code." }
    }
}
