import MeatboxCore
import SwiftUI

struct IOSSettingsView: View {
    let app: IOSAppCoordinator
    @State private var removing: InboxAccount?
    @State private var busy = false
    @State private var problem: String?
    @State private var checking = true
    @State private var showingCode = false
    @State private var health: MeatboxRuntime.LocalHealth?
    @State private var about = false

    var body: some View {
        Group {
            if app.interactiveDemo {
                sampleForm
            } else {
                accountForm
            }
        }
        .fullScreenCover(isPresented: $about) { AboutView() }
    }

    private var aboutSection: some View {
        Section {
            Button("About Meatbox") { about = true }
        }
    }

    private var sampleForm: some View {
        Form {
            Section {
                Button(action: app.leaveSampleInbox) {
                    Text("Connect a server")
                        .font(Appearance.body)
                        .frame(maxWidth: .infinity, minHeight: Appearance.target,
                               alignment: .leading)
                        .contentShape(Rectangle())
                }
                .tint(.meatbox)
                .accessibilityHint("Returns to pairing and clears sample answers.")
            } header: {
                Text("Sample inbox").textCase(nil).font(Appearance.section)
            } footer: {
                Text("Leaving the sample inbox clears your answers.")
                    .font(.footnote)
            }
            aboutSection
        }
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { app.settings = false }
            }
        }
    }

    private var accountForm: some View {
        Form {
            if let notifications = app.notifications {
                IOSNotificationSettingsView(controller: notifications)
            }
            let current = app.allAccounts.first(where: { $0.id == app.accountId })
            if let account = current {
                Section("Account") {
                    LabeledContent("Name", value: account.name)
                    if app.isUsingCloudTransport {
                        LabeledContent("Server", value: "iCloud")
                    } else {
                        HStack {
                            Text("Server")
                            Spacer(minLength: 12)
                            VStack(alignment: .trailing, spacing: 3) {
                                Text(account.endpoint.serverHost).foregroundStyle(.secondary)
                                if !checking, health != nil {
                                    HStack(spacing: 4) {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(.green).accessibilityHidden(true)
                                        Text("Connected")
                                    }.font(.footnote)
                                }
                            }.multilineTextAlignment(.trailing)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityElement(children: .combine)
                    }
                    if let date = app.inbox?.lastRefresh {
                        LabeledContent("Last refresh", value: date.inboxTimestamp).monospacedDigit()
                    }
                    if !app.isUsingCloudTransport {
                        Button("Add Device") { showingCode = true }
                    }
                    Button("Refresh") {
                        run {
                            await app.refresh()
                            await app.notifications?.refreshStatus()
                            await checkHealth()
                        }
                    }
                    if !app.isUsingCloudTransport {
                        DisclosureGroup("Connection details") {
                            if checking {
                                ProgressView("Checking connection…")
                            } else if let health {
                                Label("Connected", systemImage: "checkmark.circle")
                                LabeledContent("Server", value: health.app)
                                LabeledContent("Schema", value: String(health.schemaVersion))
                                LabeledContent("Endpoint", value: health.endpoint)
                                    .textSelection(.enabled)
                                LabeledContent("Protocol version",
                                               value: String(MeatboxRuntime.schemaVersion))
                            } else {
                                Label(
                                    "Can’t reach \(account.endpoint.serverHost)",
                                    systemImage: "server.rack"
                                )
                                .foregroundStyle(.red)
                                Button("Try Again") { run { await checkHealth() } }
                            }
                        }
                        .task(id: account.id) { await checkHealth() }
                    }
                }.disabled(busy)
                if app.demo == nil, let transport = app.sessions?.transport {
                    Section {
                        AfterPreviewsToggle(transport: transport,
                                            lastRefresh: app.inbox?.lastRefresh)
                            .id(ObjectIdentifier(transport))
                    }.disabled(busy)
                }
            }
            Section {
                ForEach(app.allAccounts) { account in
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
                if let problem {
                    Text(problem)
                }
            }.disabled(app.demo != nil || busy)
            if let current, app.demo == nil {
                Section {
                    Button("Remove from this device…", role: .destructive) { removing = current }
                }.disabled(busy)
            }
            aboutSection
        }
        .onChange(of: app.accountId) { showingCode = false }
        .sheet(isPresented: $showingCode) {
            if let transport = app.sessions?.transport {
                PairingQRCode(transport: transport)
            }
        }
        .sheet(isPresented: Binding(get: {
            app.approval.request != nil && !showingCode
        }, set: { _ in })) { PairingPrompt(approval: app.approval) }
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
            Button("Remove", role: .destructive) {
                if app.demo == nil {
                    run { try await app.revoke(account) }
                }
            }
        } message: { _ in Text("Other devices stay connected.") }
    }

    private func checkHealth() async {
        checking = true
        let transport = app.sessions?.transport
        let status = try? await transport?.health()
        if transport === app.sessions?.transport {
            health = status
            checking = false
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
