import MeatboxCore
import SwiftUI

struct IOSSettingsView: View {
    let app: IOSAppCoordinator
    @State private var removing: InboxAccount?
    @State private var busy = false
    @State private var problem: String?
    @State private var health: MeatboxRuntime.LocalHealth?

    var body: some View {
        Form {
            if let notifications = app.notifications {
                IOSNotificationSettingsView(controller: notifications)
            }
            Section("Account") {
                if let account = app.accounts.first(where: { $0.id == app.accountId }) {
                    Text(account.name).font(.headline)
                    Text(account.endpoint.absoluteString).textSelection(.enabled)
                    if let date = app.inbox?.lastRefresh {
                        LabeledContent("Last refresh", value: date.formatted())
                    }
                    Button("Refresh") { run { await app.refresh() } }
                    DisclosureGroup("Connection details") {
                        if let health {
                            Label("Connected", systemImage: "checkmark.circle")
                            Text("\(health.app) · Schema \(health.schemaVersion)")
                            Text(health.endpoint)
                        } else {
                            Label("Unavailable", systemImage: "wifi.slash")
                        }
                        Button("Refresh") { run { await checkHealth() } }
                    }.task(id: account.id) { await checkHealth() }
                }
                ForEach(app.accounts) { account in
                    if account.id != app.accountId {
                        Button("Switch to \(account.name)") { run { try await app.select(account) }
                        }
                        if app.accountId == nil {
                            Button("Remove \(account.name)…", role: .destructive) {
                                removing = account
                            }
                        }
                    }
                }
                Button("Add account") {
                    app.settings = false
                    app.pairing = true
                }
                if let current = app.accounts.first(where: { $0.id == app.accountId }) {
                    Button("Remove from this device…", role: .destructive) { removing = current }
                }
                if let problem {
                    Text(problem)
                }
            }.disabled(app.demo != nil || busy)
        }
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { app.settings = false }
            }
        }
        .confirmationDialog("Remove this account and its local drafts?", isPresented: Binding(
            get: { removing != nil }, set: {
                if !$0 {
                    removing = nil
                }
            }
        ), titleVisibility: .visible, presenting: removing) { account in
            Button("Remove", role: .destructive) { run { try await app.revoke(account) } }
        } message: { _ in Text("Other devices stay connected.") }
    }

    private func checkHealth() async {
        let transport = app.sessions.transport
        let status = try? await transport?.health()
        if transport === app.sessions.transport {
            health = status
        }
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        busy = true
        problem = nil
        Task {
            defer { busy = false }
            do { try await action() } catch { problem = "Couldn’t update this account." }
        }
    }
}
