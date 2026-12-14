import AppKit
import MeatboxCore
import SwiftUI

@main
struct MeatboxMacApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        Window(MeatboxRuntime.appName, id: "main") {
            HealthView()
        }
        .windowResizability(.contentSize)
    }
}

private struct HealthView: View {
    @State private var health: MeatboxRuntime.LocalHealth?

    var body: some View {
        VStack {
            if let health {
                Text(health.app).font(.title)
                Text("Schema \(health.schemaVersion)")
                Text(verbatim: health.endpoint)
                Text("Connected")
            } else {
                Text("Unavailable").font(.title)
                Text(verbatim: MeatboxRuntime.defaultEndpoint)
            }
            Button("Refresh") { Task { await refresh() } }
        }
        .padding()
        .task { await refresh() }
    }

    private func refresh() async {
        health = try? await MeatboxRuntime.fetchHealth()
    }
}

private final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_: NSApplication) -> Bool {
        true
    }
}
