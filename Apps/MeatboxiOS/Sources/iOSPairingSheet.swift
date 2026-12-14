import MeatboxCore
import SwiftUI
@preconcurrency import UserNotifications

private struct PairingPreview {
    let client: HTTPInboxTransport
    let code: PairingCode
    let offer: PairingOffer
}

struct IOSPairingSheet: View {
    let app: IOSAppCoordinator
    @State private var endpoint = MeatboxRuntime.defaultEndpoint
    @State private var secret = ""
    @State private var shortCode = false
    @State private var inspection: PairingPreview?
    @State private var removing: InboxAccount?
    @State private var busy = false
    @State private var issue: String?
    @State private var health: MeatboxRuntime.LocalHealth?
    @State private var notificationStatus: UNAuthorizationStatus?

    var body: some View {
        Form {
            if let inspection {
                preview(inspection.client, inspection.code, inspection.offer)
            } else {
                accounts
                inputs
                if app.inbox == nil {
                    localStatus
                }
            }
            if busy {
                ProgressView()
            }
            if let issue {
                Text(issue).foregroundStyle(.red)
            }
        }
        .disabled(busy)
        .navigationTitle(app.inbox == nil ? "Pair inbox" : "Settings")
        .toolbar {
            if app.inbox != nil {
                Button("Done") { app.settings = false }
            }
        }
        .task(id: app.pairingURL) {
            if let url = app.pairingURL {
                app.pairingURL = nil
                secret = url.absoluteString
                inspect()
            }
        }
        .task {
            if app.inbox == nil {
                health = try? await MeatboxRuntime.fetchHealth()
            }
            notificationStatus = await UNUserNotificationCenter.current()
                .notificationSettings().authorizationStatus
        }
        .confirmationDialog("Remove this account and its local drafts?", isPresented: Binding(
            get: { removing != nil }, set: {
                if !$0 {
                    removing = nil
                }
            }
        ), titleVisibility: .visible, presenting: removing) { account in
            Button("Revoke access on this iPhone", role: .destructive) {
                run { try app.revoke(account) }
            }
        }
    }

    @ViewBuilder private var accounts: some View {
        if !app.accounts.isEmpty {
            Section("Accounts") {
                ForEach(app.accounts) { account in
                    VStack(alignment: .leading) {
                        Button {
                            run { try await app.select(account) }
                        } label: {
                            VStack(alignment: .leading) {
                                if app.accountId == account.id {
                                    Label(account.name, systemImage: "checkmark")
                                } else {
                                    Text(account.name)
                                }
                                Text(account.endpoint.absoluteString).font(.footnote)
                            }
                            .frame(minHeight: 44)
                        }
                        .buttonStyle(.borderless)
                        Button("Remove from iPhone", role: .destructive) { removing = account }
                            .buttonStyle(.borderless)
                            .frame(minHeight: 44)
                    }
                }
                if notificationStatus == .notDetermined {
                    Button("Notify me about new requests") {
                        run {
                            let center = UNUserNotificationCenter.current()
                            _ = try await center.requestAuthorization(options: [.alert, .badge])
                            notificationStatus = await center.notificationSettings()
                                .authorizationStatus
                        }
                    }
                }
            }
        }
    }

    private var inputs: some View {
        Section("Connect") {
            TextField("Server URL", text: $endpoint, axis: .vertical)
                .keyboardType(.URL)
            Picker("Pair with", selection: $shortCode) {
                Text("Link or token").tag(false)
                Text("Short code").tag(true)
            }
            .pickerStyle(.segmented)
            SecureField(shortCode ? "Short code" : "Paste link or token", text: $secret)
            Button("Inspect", action: inspect).disabled(secret.isEmpty)
        }
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
    }

    private var localStatus: some View {
        Section("Local server") {
            if let health {
                Label("Connected", systemImage: "checkmark.circle")
                Text("\(health.app) · Schema \(health.schemaVersion)")
                Text(health.endpoint)
            } else {
                Label("Unavailable", systemImage: "wifi.slash")
                Text(MeatboxRuntime.defaultEndpoint)
            }
            Button("Refresh") {
                Task { health = try? await MeatboxRuntime.fetchHealth() }
            }
        }
    }

    private func inspect() {
        run {
            let input = secret.trimmingCharacters(in: .whitespacesAndNewlines)
            var address = endpoint
            var code: PairingCode = shortCode ? .shortCode(input) : .token(input)
            if let parts = URLComponents(string: input), parts.scheme == "meatbox" {
                if parts.host == "request", let url = parts.url {
                    try await app.route(url)
                    return
                }
                guard parts.host == "pair", let items = parts.queryItems,
                      let server = items.first(where: { $0.name == "url" })?.value,
                      let token = items.first(where: { $0.name == "token" })?.value,
                      !token.isEmpty else { throw URLError(.badURL) }
                address = server
                code = .token(token)
            }
            guard let url = URL(string: address) else { throw URLError(.badURL) }
            let client = try HTTPInboxTransport(endpoint: url)
            let offer = try await client.inspect(code)
            inspection = PairingPreview(client: client, code: code, offer: offer)
            secret = ""
        }
    }

    @ViewBuilder private func preview(
        _ client: HTTPInboxTransport, _ code: PairingCode, _ offer: PairingOffer
    ) -> some View {
        Section("Pair with") {
            Text(offer.accountDisplayName).font(.headline)
            Text(offer.publicUrl.absoluteString)
            Text(offer.label)
            Text("Expires \(offer.expiresAt.instant.formatted())")
        }
        Section("Projects") {
            if offer.allowedProjects.isEmpty {
                Text("No projects listed")
            }
            ForEach(offer.allowedProjects.indices, id: \.self) { index in
                let project = offer.allowedProjects[index]
                Text(project["displayName"]?.string ?? project.string ??
                    (try? project.canonicalJSON()) ?? "Unknown project")
            }
        }
        Section("Access") {
            ForEach(offer.allowedOperations, id: \.self) { Text($0) }
        }
        Section {
            Button("Join \(offer.accountDisplayName)") {
                run {
                    guard offer.expiresAt.instant > Date() else { throw URLError(.timedOut) }
                    let result = try await client.exchange(code, deviceName: UIDevice.current.name)
                    try await app.join(result, offer: offer)
                }
            }
            .disabled(offer.expiresAt.instant <= Date())
            Button("Cancel", role: .cancel) {
                inspection = nil
                issue = nil
                Task { await client.stop() }
            }
        }
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        issue = nil
        Task {
            defer { busy = false }
            do {
                try await action()
            } catch {
                issue = "Couldn’t connect. Check the server, account and code."
            }
        }
    }
}
