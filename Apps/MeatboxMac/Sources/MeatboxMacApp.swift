import MeatboxCore
import SwiftUI

@main
struct MeatboxMacApp: App {
    @NSApplicationDelegateAdaptor private var delegate: MacAppCoordinator

    var body: some Scene {
        Settings { MacSettingsView(workspace: delegate.workspace) }
            .commands {
                CommandGroup(replacing: .newItem) {
                    Button("Open Inbox") { delegate.openInbox() }.keyboardShortcut("n")
                    Button("Toggle Compact Panel") { delegate.toggleCompact() }
                    Button("Refresh") { Task { await delegate.workspace.refreshManually() } }
                        .keyboardShortcut("r")
                    Button("Send Answer") { delegate.sendAnswer() }
                        .keyboardShortcut(.return, modifiers: .command)
                }
                CommandGroup(replacing: .appSettings) {
                    Button("Settings / Pairing…") { delegate.settings() }
                        .keyboardShortcut(",")
                }
            }
    }
}
