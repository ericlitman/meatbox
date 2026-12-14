import MeatboxCore
import SwiftUI
import UIKit

@main
final class MeatboxiOSApp: UIResponder, UIApplicationDelegate {}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    let coordinator = IOSAppCoordinator()
    private var launchURL: URL?

    func scene(
        _ scene: UIScene,
        willConnectTo _: UISceneSession,
        options: UIScene.ConnectionOptions
    ) {
        guard let scene = scene as? UIWindowScene else { return }
        launchURL = options.urlContexts.first?.url
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: InboxRoot(app: coordinator))
        self.window = window
        window.makeKeyAndVisible()
    }

    func scene(_: UIScene, openURLContexts contexts: Set<UIOpenURLContext>) {
        if let url = contexts.first?.url {
            coordinator.open(url)
        }
    }

    func sceneWillEnterForeground(_: UIScene) {
        coordinator.open(launchURL)
        launchURL = nil
    }
}

private struct InboxRoot: View {
    @Bindable var app: IOSAppCoordinator

    var body: some View {
        Group {
            if let store = app.inbox {
                IOSInboxView(app: app, store: store)
                    .id(ObjectIdentifier(store))
            } else if app.starting {
                ProgressView()
            } else {
                NavigationStack {
                    IOSPairingSheet(app: app)
                }
            }
        }
        .sheet(isPresented: $app.settings) {
            NavigationStack { IOSPairingSheet(app: app) }
        }
        .onChange(of: app.strandedPairing) { _, stranded in
            if stranded {
                app.settings = true
            }
        }
        .alert("Meatbox", isPresented: Binding(
            get: { app.error != nil }, set: {
                if !$0 {
                    app.error = nil
                }
            }
        )) {
            Button("OK") { app.error = nil }
        } message: {
            Text(app.error ?? "")
        }
        .tint(Color(uiColor: .systemIndigo))
    }
}
