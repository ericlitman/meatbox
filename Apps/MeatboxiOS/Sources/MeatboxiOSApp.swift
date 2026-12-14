import MeatboxCore
import SwiftUI
import UIKit

@main
final class MeatboxiOSApp: UIResponder, UIApplicationDelegate {}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(
        _ scene: UIScene,
        willConnectTo _: UISceneSession,
        options _: UIScene.ConnectionOptions
    ) {
        guard let scene = scene as? UIWindowScene else { return }

        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: HealthView())
        self.window = window
        window.makeKeyAndVisible()
    }

    func sceneDidBecomeActive(_: UIScene) {
        Task { await DeviceCheckActivityController.endExpired() }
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
        .task { await refresh() }
    }

    private func refresh() async {
        health = try? await MeatboxRuntime.fetchHealth()
    }
}
