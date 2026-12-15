import MeatboxCore
import SwiftUI

@MainActor @Observable
final class MacSettingsWindow: NSObject, NSWindowDelegate {
    private unowned let coordinator: MacAppCoordinator
    private var window: NSWindow?
    private var previous: MacSurface.Page?
    var showingCode = false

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
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 480),
                              styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "Meatbox Settings"
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.minSize = NSSize(width: 360, height: 320)
        window.delegate = self
        let host = NSHostingView(rootView: MacSettingsView(
            workspace: coordinator.workspace, owner: self
        ))
        host.sizingOptions = []
        window.contentView = host
        window.setContentSize(NSSize(width: 520, height: 480))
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
        if previous != .pairing, coordinator.panel.surface.visiting {
            return
        }
        coordinator.panel.visit(previous == .inbox ? coordinator.panel.surface.inbox : previous)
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
    @Bindable var owner: MacSettingsWindow
    @AppStorage("hideSurround") private var hidden = false
    @AppStorage("previewOnHover") private var hover = true
    @State private var revoking = false

    var body: some View {
        Form {
            if let notifications = workspace.notifications {
                MacNotificationSettingsView(controller: notifications)
            }
            Section("Notch & Shortcut") {
                Toggle("Show at top of screen", isOn: Binding(
                    get: { !hidden }, set: { hidden = !$0 }
                )).onChange(of: hidden) { workspace.coordinator?.updateAttention() }
                Toggle("Preview on hover", isOn: $hover).disabled(hidden)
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
            Section("Account") {
                if let current = workspace.current {
                    Text(current.name).font(.headline)
                    Text(current.endpoint.absoluteString).textSelection(.enabled)
                    if let date = workspace.store?.lastRefresh {
                        LabeledContent("Last refresh", value: date.formatted())
                    }
                    Button("Refresh") { Task { await workspace.refreshManually() } }
                }
                ForEach(workspace.accounts) { account in
                    if workspace.current?.id != account.id {
                        Button("Switch to \(account.name)") {
                            Task { await workspace.switchAccount(account.id) }
                        }
                    }
                }
                Button("Add account") { owner.pair() }
                Button("Show pairing QR code") { owner.showingCode = true }
                if workspace.current != nil {
                    Button("Remove from this device…", role: .destructive) { revoking = true }
                }
                if let message = workspace.message {
                    Text(message)
                }
            }.disabled(workspace.switching || workspace.preview)
            Section("Advanced") {
                DisclosureGroup("Local Service") { helperControls }
            }.disabled(workspace.preview)
        }
        .formStyle(.grouped)
        .task { await workspace.checkLocalHealth() }
        .sheet(isPresented: $owner.showingCode) { PairingQRCode(workspace: workspace) }
        .alert("Remove this account and its local drafts?", isPresented: $revoking) {
            Button("Remove", role: .destructive) { Task { await workspace.revoke() } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Other devices stay connected.") }
    }

    @ViewBuilder private var helperControls: some View {
        @Bindable var helper = workspace.helper
        let occupied = workspace.health != nil && !helper.running
        if occupied {
            Text("Another service is using port 7420.")
        } else if !helper.available {
            Text("This build doesn’t include the local service.")
        } else if helper.running {
            Text(workspace.health == nil ? "Starting…" : "Running")
            Text("Stop the service to change access. Quitting Meatbox stops it.")
        } else {
            Text("Stopped")
        }
        Picker("Access", selection: $helper.network) {
            Text("This Mac only").tag(false)
            Text("Other devices on my network").tag(true)
        }.disabled(helper.running || occupied)
        if helper.running {
            Button("Stop") {
                helper.stop()
                Task { await workspace.checkLocalHealth() }
            }
        } else if helper.available, !occupied {
            Button("Start") { helper.start() }
        }
        if let problem = helper.problem {
            Text(problem).foregroundStyle(.red)
        }
        DisclosureGroup("Connection details") {
            if let health = workspace.health {
                Label("Connected", systemImage: "checkmark.circle")
                Text("\(health.app) · Schema \(health.schemaVersion)")
                Text(health.endpoint).textSelection(.enabled)
            } else {
                Label("Unavailable", systemImage: "wifi.slash")
                Text(MeatboxRuntime.defaultEndpoint)
            }
            Button("Refresh") { Task { await workspace.checkLocalHealth() } }
        }
        .task(id: helper.running) {
            while helper.running, workspace.health == nil, !Task.isCancelled {
                await workspace.checkLocalHealth()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }
}
