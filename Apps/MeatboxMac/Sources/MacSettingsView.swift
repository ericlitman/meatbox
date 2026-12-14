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
            if let notifications = workspace.notifications {
                MacNotificationSettingsView(controller: notifications)
            }
            Section("Local Service") { helperControls }
                .disabled(workspace.preview)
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
            PairingView(workspace: workspace)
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

struct PairingEntry: Equatable {
    var endpoint = MeatboxRuntime.defaultEndpoint
    var input = ""
    var shortCode = false

    var parsed: Self? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.lowercased().hasPrefix("meatbox:") else { return self }
        guard let link = URLComponents(string: text), link.scheme?.lowercased() == "meatbox",
              link.host?.lowercased() == "pair",
              let url = link.queryItems?.first(where: { $0.name == "url" })?.value,
              let token = link.queryItems?.first(where: { $0.name == "token" })?.value,
              !url.isEmpty, !token.isEmpty
        else { return nil }
        return Self(endpoint: url, input: token, shortCode: false)
    }

    var code: PairingCode {
        shortCode ? .shortCode(input) : .token(input)
    }
}

private struct PairingView: View {
    private enum Step {
        case entry, inspecting
        case offer(PairingOffer, endpoint: URL, code: PairingCode)
        case joining(PairingOffer)
    }

    let workspace: MacWorkspace
    @Environment(\.dismiss) private var dismiss
    @State private var step = Step.entry
    @State private var entry = PairingEntry()
    @State private var problem: String?
    @State private var attempt: Task<Void, Never>?

    private var shown: PairingOffer? {
        switch step {
        case let .offer(offer, _, _), let .joining(offer): offer
        case .entry, .inspecting: nil
        }
    }

    private var busy: Bool {
        switch step {
        case .inspecting, .joining: true
        case .entry, .offer: false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Pair Account").font(.title2.bold())
            if let offer = shown {
                Text(offer.accountDisplayName).font(.headline)
                Text(offer.publicUrl.absoluteString)
                Text(offer.allowedOperations.joined(separator: ", "))
                Text(offer.publicKeyEd25519).font(.caption.monospaced()).textSelection(.enabled)
            } else {
                Group {
                    TextField("Service URL", text: $entry.endpoint)
                    Picker("Pair with", selection: $entry.shortCode) {
                        Text("Link or token").tag(false)
                        Text("Short code").tag(true)
                    }.pickerStyle(.segmented)
                    SecureField(entry.shortCode ? "Short code" : "Pairing link or token",
                                text: $entry.input)
                }.disabled(busy)
            }
            if let problem {
                Text(problem).foregroundStyle(.red)
            }
            HStack {
                Button("Cancel") { cancel() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(shown == nil ? "Inspect" : "Join") { proceed() }
                    .disabled(busy || entry.input.isEmpty).keyboardShortcut(.defaultAction)
            }
        }
        .padding(24).frame(width: 440)
        .onChange(of: workspace.pairingLink, initial: true) { receive(workspace.pairingLink) }
        .onDisappear { stopAttempt() }
    }

    private func stopAttempt() {
        attempt?.cancel()
        attempt = nil
    }

    private func cancel() {
        stopAttempt()
        dismiss()
    }

    private func receive(_ link: String) {
        guard !link.isEmpty else { return }
        if case .joining = step {
            return
        }
        workspace.pairingLink = ""
        stopAttempt()
        step = .entry
        problem = nil
        accept(PairingEntry(endpoint: entry.endpoint, input: link, shortCode: entry.shortCode))
    }

    @discardableResult
    private func accept(_ candidate: PairingEntry) -> Bool {
        guard let parsed = candidate.parsed else {
            entry = PairingEntry(endpoint: candidate.endpoint, shortCode: candidate.shortCode)
            problem = "Invalid pairing link."
            return false
        }
        entry = parsed
        return true
    }

    private func proceed() {
        switch step {
        case .entry: inspect()
        case let .offer(offer, endpoint, code): join(offer, endpoint: endpoint, code: code)
        case .inspecting, .joining: break
        }
    }

    private func inspect() {
        problem = nil
        guard accept(entry) else { return }
        guard let url = URL(string: entry.endpoint) else {
            problem = "Pairing failed. Check the service address and code."
            return
        }
        let code = entry.code
        step = .inspecting
        attempt = Task {
            do {
                let offer = try await HTTPInboxTransport(endpoint: url).inspect(code)
                guard !Task.isCancelled else { return }
                step = .offer(offer, endpoint: url, code: code)
            } catch {
                guard !Task.isCancelled else { return }
                step = .entry
                problem = "Pairing failed. Check the service address and code."
            }
        }
    }

    private func join(_ offer: PairingOffer, endpoint url: URL, code: PairingCode) {
        step = .joining(offer)
        problem = nil
        attempt = Task {
            do {
                let transport = try HTTPInboxTransport(endpoint: url)
                let pair = try await transport.exchange(code, deviceName: "Meatbox for Mac")
                try Task.checkCancellation()
                guard pair.accountId == offer.accountId,
                      pair.publicKeyEd25519 == offer.publicKeyEd25519
                else {
                    throw InboxError.wrongAccount
                }
                try workspace.join(pair, endpoint: url)
                attempt = nil
                guard !workspace.pairingLink.isEmpty else {
                    dismiss()
                    return
                }
                step = .entry
                receive(workspace.pairingLink)
            } catch {
                guard !Task.isCancelled else { return }
                attempt = nil
                step = .offer(offer, endpoint: url, code: code)
                problem = "Pairing failed. Check the service address and code."
                receive(workspace.pairingLink)
            }
        }
    }
}
