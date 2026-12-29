import MeatboxCore
import SwiftUI

extension MacSettingsView {
    @ViewBuilder var t3Controls: some View {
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
                if connected || !health.hosts.isEmpty {
                    Button("Sync hosts") {
                        integration.failedHostUpdates.removeAll()
                        Task {
                            await workspace.refreshLocalCLI()
                            await workspace.updateT3(.refresh)
                        }
                    }
                }
                Button(connected ? "Edit projects" : "Connect…") {
                    owner.setup(connected ? .editProjects : .connect)
                }
            }
            .buttonStyle(.bordered)
            .disabled(workspace.setup.busy)
        }
        ForEach(health.hosts) { host in
            VStack(alignment: .leading) {
                LabeledContent(host.name, value: host.status)
                switch host.action {
                case .openT3Code:
                    Button("Open T3 Code") {
                        Task { await integration.openLinkedEnvironments() }
                    }
                case let .copyCommand(command):
                    Button("Copy setup command") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(command, forType: .string)
                    }
                case nil:
                    EmptyView()
                }
            }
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
}
