import MeatboxCore
import SwiftUI

@MainActor @Observable
final class MacSettingsWindow: NSObject, NSWindowDelegate {
    private unowned let coordinator: MacAppCoordinator
    private var window: NSWindow?
    private var previous: MacSurface.Page?
    var showingCode = false
    var isOpen: Bool {
        window != nil
    }

    func owns(_ window: NSWindow) -> Bool {
        self.window === window
    }

    init(coordinator: MacAppCoordinator) {
        self.coordinator = coordinator
    }

    func open() {
        guard !coordinator.workspace.joining else { return }
        if let window {
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            return
        }
        let panel = coordinator.panel
        if panel.surface.visiting, !panel.surface.detached {
            guard panel.surface.save() else { return }
            previous = panel.surface.page
            panel.dismiss()
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 720),
                              styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "Settings"
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.minSize = NSSize(width: 360, height: 320)
        window.delegate = self
        let host = NSHostingView(rootView: MacSettingsView(
            workspace: coordinator.workspace, owner: self
        ))
        host.sizingOptions = []
        window.contentView = host
        window.initialFirstResponder = host
        window.setContentSize(NSSize(width: 520, height: 720))
        self.window = window
        window.center()
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    func close() {
        window?.performClose(nil)
    }

    func clearCode() {
        showingCode = false
    }

    func setup(_ intent: T3SetupIntent? = nil) {
        previous = .setup
        window?.close()
        if let intent {
            coordinator.workspace.setup.begin(intent)
        }
    }

    func pair() {
        previous = .pairing
        window?.close()
    }

    func reset() {
        clearCode()
        if window != nil {
            previous = .inbox
        }
    }

    func windowWillClose(_: Notification) {
        clearCode()
        window = nil
        defer { previous = nil }
        guard let previous else { return }
        if previous != .pairing, previous != .setup, coordinator.panel.surface.visiting {
            return
        }
        coordinator.panel.visit(previous)
    }
}

struct MacSettingsView: View {
    let workspace: MacWorkspace
    @Bindable var owner: MacSettingsWindow
    @AppStorage("hideSurround") private var hidden = false
    @AppStorage("previewOnHover") private var hover = true
    @State private var revoking: SavedAccount?

    var body: some View {
        Form {
            Section("Notch & Shortcut") {
                Toggle("Show at top of screen", isOn: Binding(
                    get: { !hidden }, set: { hidden = !$0 }
                )).tint(Color.meatbox)
                    .onChange(of: hidden) { workspace.coordinator?.updateAttention() }
                Toggle("Preview on hover", isOn: $hover).tint(Color.meatbox)
                    .onChange(of: hover) { workspace.coordinator?.updateAttention() }
                    .disabled(hidden)
                let shortcut = workspace.shortcut
                Picker("Open Meatbox", selection: Binding(
                    get: { shortcut.letter }, set: { shortcut.register($0) }
                )) {
                    Text("⌥⌘I").tag("I")
                    Text("⌥⌘M").tag("M")
                }
                if shortcut.conflict {
                    Label("Shortcut unavailable. Choose another.",
                          systemImage: "exclamationmark.triangle")
                }
            }
            if let notifications = workspace.notifications {
                MacNotificationSettingsView(controller: notifications)
            }
            Section("Account") {
                if workspace.current == nil || workspace.setup.inProgress {
                    Button("Continue setup") { owner.setup() }
                } else {
                    Button("Configure Server…") { owner.setup() }
                }
                if let current = workspace.current {
                    LabeledContent("Name", value: current.name)
                    LabeledContent("Server", value: current.endpoint.serverHost)
                        .textSelection(.enabled)
                    if let date = workspace.store?.lastRefresh {
                        LabeledContent("Last refresh", value: date.inboxTimestamp).monospacedDigit()
                    }
                }
                if let transport = workspace.transport {
                    AfterPreviewsToggle(transport: transport,
                                        lastRefresh: workspace.store?.lastRefresh)
                        .id(ObjectIdentifier(transport))
                }
                ForEach(workspace.accounts) { account in
                    if workspace.current?.id != account.id {
                        Button("Switch to \(account.name)") {
                            Task { await workspace.switchAccount(account.id) }
                        }
                    }
                }
                ViewThatFits(in: .horizontal) {
                    HStack { Spacer(); accountActions }
                    VStack(alignment: .trailing) { accountActions }
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }.buttonStyle(.bordered)
                if let current = workspace.current {
                    HStack {
                        Spacer()
                        Button("Remove from This Mac…", role: .destructive) { revoking = current }
                            .foregroundStyle(.red)
                            .tint(.red)
                            .buttonStyle(.bordered)
                    }
                }
                if let message = workspace.message {
                    Text(message)
                }
            }
            .disabled(workspace.switching || workspace.preview || workspace.setup
                .step == .installing)
            if workspace.transport != nil {
                Section("T3 Code") { t3Controls }.disabled(workspace.preview)
            }
            if let updater = workspace.updater {
                updatesSection(updater)
            }
            Section("Advanced") {
                DisclosureGroup("Local Service") { helperControls }
                    .fullRowDisclosure()
            }.disabled(workspace.preview)
        }
        .formStyle(.grouped).tint(.meatbox)
        .focusSection()
        .safeAreaInset(edge: .bottom, spacing: 0) {
            Button("About Meatbox") { workspace.coordinator?.about() }
                .frame(maxWidth: .infinity)
                .padding(12)
                .background(.bar)
                .overlay(alignment: .top) { Divider() }
        }
        .task { await workspace.checkLocalHealth() }
        .task(id: workspace.current?.id) {
            await workspace.t3Integration.checkServer(owner: workspace.transport)
        }
        .onChange(of: workspace.current?.id) {
            owner.clearCode()
            revoking = nil
        }
        .sheet(isPresented: $owner.showingCode) {
            if let transport = workspace.transport {
                PairingQRCode(transport: transport)
            }
        }
        .sheet(isPresented: Binding(get: {
            workspace.approval.request != nil && !owner.showingCode
        }, set: { _ in })) { PairingPrompt(approval: workspace.approval) }
        .alert(
            "Remove \(revoking?.name ?? "this account") and its local drafts?",
            isPresented: Binding(get: { revoking != nil }, set: { _ in revoking = nil }),
            presenting: revoking
        ) { account in
            Button("Remove", role: .destructive) { Task { await workspace.revoke(account.id) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in Text("Other devices stay connected.") }
    }

    @ViewBuilder private var accountActions: some View {
        if workspace.current != nil {
            Button("Refresh") { Task { await workspace.refreshManually() } }
        }
        Button("Add Account…") { owner.pair() }
        if workspace.transport != nil {
            Button("Add Device") { owner.showingCode = true }
        }
    }

    private func updatesSection(_ updater: MacUpdaterController) -> some View {
        Section("Updates") {
            LabeledContent("Version", value: updater.installedVersion).monospacedDigit()
            Toggle("Automatic updates", isOn: Binding(
                get: { updater.automaticUpdates }, set: { updater.setAutomaticUpdates($0) }
            )).tint(Color.meatbox)
            HStack {
                Spacer()
                Button("Check for Updates…") {
                    updater.checkForUpdates { workspace.coordinator?.panel.surface.save() ?? true }
                }.disabled(!updater.canInvokeCheck)
            }
        }
    }

    @ViewBuilder private var t3Controls: some View {
        let integration = workspace.t3Integration
        let connected = integration.state == .connected
        let managed = UserDefaults.standard.string(forKey: "managedAccount")
        let health = integration.health(
            serverHost: workspace.current?.endpoint.serverHost ?? "server",
            serverCommand: managed == workspace.current?.id.stringValue
                ? nil : "\(LinkedHostSetup.binary) setup t3"
        )
        Text(connected ? health.summary : integration.state.rawValue)
        if integration.operating {
            Button("Cancel") { integration.cancel() }
        } else {
            HStack {
                Spacer()
                Button(connected ? "Edit projects" : "Connect…") {
                    owner.setup(connected ? .editProjects : .connect)
                }
                .buttonStyle(.bordered)
                .disabled(workspace.setup.busy)
            }
        }
        ForEach(health.attention) { host in
            LabeledContent(host.name, value: host.problem)
            HStack {
                Button("Retry") {
                    integration.failedHostUpdates.removeAll()
                    Task {
                        await workspace.refreshLocalCLI()
                        await workspace.updateT3(.refresh)
                    }
                }
                if let command = host.command {
                    Button("Copy setup command") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(command, forType: .string)
                    }
                }
            }
            .disabled(integration.operating || workspace.setup.busy)
        }
        if !integration.operating {
            HStack {
                Spacer()
                Button("Uninstall", role: .destructive) {
                    Task { await workspace.updateT3(.uninstall) }
                }
                .foregroundStyle(.red)
                .tint(.red)
                .buttonStyle(.bordered)
                .disabled(workspace.setup.busy)
            }
        }
    }

    @ViewBuilder private var helperControls: some View {
        @Bindable var helper = workspace.helper
        let occupied = workspace.health != nil && !helper.running
        if occupied {
            Text("Another service is using port 7420.")
        } else if !helper.available {
            Text("This build doesn’t include the local service.")
        } else {
            Text(helper.description)
        }
        Picker("Access", selection: $helper.network) {
            Text("This Mac only").tag(false)
            Text("Other devices on my network").tag(true)
        }.disabled(helper.running || occupied)
        if helper.running {
            if !helper.network, workspace.transport != nil {
                HTTPSSetup(workspace: workspace)
            }
            Button("Stop") { Task { await helper.stop() } }
        } else if helper.available, !occupied {
            Button("Start") { Task { await helper.start() } }
        }
        DisclosureGroup("Connection details") {
            if let health = workspace.health {
                Label("Connected", systemImage: "checkmark.circle")
                LabeledContent("Server", value: health.app)
                LabeledContent("Schema", value: String(health.schemaVersion))
                LabeledContent("Endpoint", value: health.endpoint).textSelection(.enabled)
                LabeledContent("Protocol version", value: String(MeatboxRuntime.schemaVersion))
            } else {
                Label("Unavailable", systemImage: "wifi.slash")
                Text(MeatboxRuntime.defaultEndpoint)
            }
            Button("Refresh") { Task { await workspace.checkLocalHealth() } }
        }
        .fullRowDisclosure()
        .task(id: helper.running) {
            await workspace.checkLocalHealth()
            while helper.running, workspace.health == nil, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                await workspace.checkLocalHealth()
            }
        }
    }
}
