import AppKit
import MeatboxCore
import SwiftUI
@preconcurrency import UserNotifications

@MainActor
final class MacAppCoordinator: NSObject, NSApplicationDelegate {
    let workspace = MacWorkspace()
    lazy var panel = NotchPanelController(workspace: workspace)
    lazy var settingsWindow = MacSettingsWindow(coordinator: self)
    private var restored = false
    private(set) var locked = false
    private var monitor: Any?
    private var updates: Task<Void, Never>?
    private var links: [URL] = []
    private var routing = 0

    func applicationDidFinishLaunching(_: Notification) {
        workspace.coordinator = self
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return keyDown(event)
        }
        #if DEBUG
            if SetupFixtures.enabled {
                SetupFixtures.present(self)
                return
            }
        #endif
        if Bundle.main.bundleURL.pathExtension == "app" {
            workspace.alerts = AppleNotificationCenter(UNUserNotificationCenter.current()) {
                NSApplication.shared.registerForRemoteNotifications()
            } received: { [weak self] in
                Task { await self?.workspace.refresh() }
            }
        }
        workspace.shortcut.invoke = { [weak self] in self?.togglePanel() }
        workspace.shortcut.register(workspace.shortcut.letter)
        observeDisplays()
        observeAttention()
        observeSummaries()
        followRoutes()
        updates = Task {
            await workspace.start()
            if workspace.preview {
                await workspace.refresh()
            }
            restored = true
            updateAttention()
            openQueuedLinks()
            if !workspace.preview {
                await workspace.refresh()
            }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                await workspace.refresh()
            }
        }
    }

    private func observeDisplays() {
        NotificationCenter.default.addObserver(
            self, selector: #selector(displaysChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(wake), name: NSWorkspace.didWakeNotification, object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(reposition),
            name: NSWorkspace.activeSpaceDidChangeNotification, object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(activeAppChanged),
            name: NSWorkspace.didActivateApplicationNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(reposition),
            name: NSWindow.didChangeBackingPropertiesNotification, object: panel.panel
        )
        for name in ["com.apple.screenIsLocked", "com.apple.screenIsUnlocked"] {
            DistributedNotificationCenter.default().addObserver(
                self, selector: #selector(lockChanged), name: Notification.Name(name), object: nil
            )
        }
    }

    func application(
        _: NSApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        workspace.alerts?.registered(deviceToken)
    }

    func application(
        _: NSApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error
    ) {
        workspace.alerts?.failed(error)
    }

    private func followRoutes() {
        withObservationTracking {
            _ = workspace.notifications?.route
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                while let route = self.workspace.notifications?.consumeRoute() {
                    await self.follow(route)
                }
                self.followRoutes()
            }
        }
    }

    private func follow(_ route: NotificationRoute) async {
        routing += 1
        let generation = routing
        switch route {
        case .review, .receipt:
            let store = workspace.store
            await workspace.refresh()
            guard routing == generation, let store, workspace.store === store else { return }
            show(route.confirmed(by: store.cache))
        case .unavailable:
            show(route)
        }
    }

    private func show(_ route: NotificationRoute) {
        switch route {
        case let .review(id, _), let .receipt(id, _, _):
            open(id)
        case let .unavailable(reason):
            workspace.message = reason.explanation
            openInbox()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows _: Bool) -> Bool {
        if panel.surface.detached {
            panel.resume()
        } else {
            openInbox()
        }
        return false
    }

    func applicationWillTerminate(_: Notification) {
        updates?.cancel()
        workspace.setup.cancel()
        workspace.approval.stop()
        workspace.helper.quit()
        workspace.shortcut.stop()
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
    }
}

extension MacAppCoordinator {
    func application(_: NSApplication, open urls: [URL]) {
        for url in urls where url.scheme?.lowercased() == "meatbox" || isRequestWebLink(url) {
            handleDeepLink(url)
        }
    }

    func application(
        _: NSApplication, continue userActivity: NSUserActivity,
        restorationHandler _: @escaping ([any NSUserActivityRestoring]) -> Void
    ) -> Bool {
        guard userActivity.activityType == NSUserActivityTypeBrowsingWeb,
              let url = userActivity.webpageURL, isRequestWebLink(url) else { return false }
        handleDeepLink(url)
        return true
    }

    private func isRequestWebLink(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && url.host()?.lowercased() == "meatbox.app"
            && ["/request", "/request/"].contains(url.path(percentEncoded: true))
    }

    private func handleDeepLink(_ url: URL) {
        let pairing = url.scheme?.lowercased() == "meatbox" && url.host()?.lowercased() == "pair"
        if !restored || workspace.joining || (!pairing && workspace.switching) {
            links.append(url)
            return
        }
        routing += 1
        if pairing {
            guard !workspace.preview else { return }
            workspace.pairingLink = url.absoluteString
            panel.visit(.pairing)
            NSApp.activate()
            return
        }
        guard let target = try? InboxActionController.parseRequestLink(url) else {
            return unavailableLink()
        }
        openRequest(target, generation: routing)
    }

    private func openRequest(_ target: RequestDeepLink, generation: Int) {
        let account = target.accountId
        let id = target.requestId
        if workspace.preview || workspace.current?.id == account {
            let request = workspace.store?.cache.requests[id]
            if request?.authority.recipientId == account, request?.revision.state != .staged {
                open(id, expectedAccount: account, activateApp: true)
                if !workspace.preview {
                    Task { await workspace.refresh() }
                }
                return
            }
            if workspace.preview {
                return unavailableLink()
            }
        } else if !workspace.accounts.contains(where: { $0.id == account }) {
            return unavailableLink("This link is for an account that isn’t paired on this Mac.")
        }
        Task {
            guard routing == generation else { return }
            if workspace.current?.id == account {
                await workspace.refresh()
            } else {
                await workspace.switchAccount(account)
            }
            guard routing == generation else { return }
            guard workspace.current?.id == account else {
                if workspace.message == nil, !panel.surface.retrySave {
                    unavailableLink()
                }
                return
            }
            open(id, expectedAccount: account, activateApp: true)
        }
    }

    private func unavailableLink(_ message: String = "This link is unavailable.") {
        workspace.message = message
        openInbox()
        NSApp.activate()
    }

    func openQueuedLinks() {
        guard restored else { return }
        let pending = links
        links = []
        application(NSApp, open: pending)
    }

    @objc func openInbox() {
        panel.visit(.inbox)
    }

    private func open(
        _ id: RequestId, expectedAccount: AccountId? = nil, activateApp: Bool = false
    ) {
        defer {
            if activateApp {
                NSApp.activate()
            }
        }
        let current = workspace.current?.id
        guard let store = workspace.store,
              expectedAccount == nil || workspace.preview || current == expectedAccount,
              let request = store.cache.requests[id],
              expectedAccount == nil || request.authority.recipientId == expectedAccount,
              request.revision.state != .staged
        else {
            workspace.message = "Request unavailable."
            openInbox()
            return
        }
        panel.visit(.review(id))
    }

    @objc func closeWindow() {
        if panel.active {
            panel.dismiss(keyboard: true)
        } else if let sheet = NSApp.keyWindow, sheet.sheetParent != nil {
            sheet.performClose(nil)
        } else {
            settingsWindow.close()
        }
    }

    @objc func settings() {
        guard !SetupFixtures.enabled else { return }
        settingsWindow.open()
    }

    func togglePanel() {
        if panel.active || panel.panel.visiting {
            panel.dismiss(keyboard: true)
        } else {
            panel.resume()
        }
    }

    @objc private func wake() {
        displaysChanged()
        Task { await workspace.refresh() }
    }

    @objc private func displaysChanged() {
        panel.displayChanged()
    }

    @objc private func reposition() {
        panel.position()
    }

    @objc private func activeAppChanged() {
        panel.activeAppChanged()
    }

    @objc private func lockChanged(_ notification: Notification) {
        locked = notification.name.rawValue == "com.apple.screenIsLocked"
        if locked {
            workspace.approval.stop()
            settingsWindow.clearCode()
            workspace.setup.lock()
        }
        panel.visibilityChanged()
        if locked, !panel.surface.visiting || panel.hover.isOpen {
            panel.dismiss()
        }
    }

    func applicationDidResignActive(_: Notification) {
        workspace.approval.stop()
        panel.visibilityChanged()
    }

    func applicationDidBecomeActive(_: Notification) {
        guard !SetupFixtures.enabled else { return }
        Task { await workspace.helper.reconcile(); await workspace.updateT3(.refresh) }
        workspace.monitorApprovals()
        panel.visibilityChanged()
        if !workspace.joining, let controller = workspace.notifications {
            Task { await controller.reconnect() }
        }
    }
}

extension MacAppCoordinator {
    func application(_: NSApplication, didReceiveRemoteNotification _: [String: Any]) {
        Task { await workspace.refresh() }
    }

    private func observeAttention() {
        withObservationTracking {
            _ = workspace.count
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeAttention() }
        }
        updateAttention()
    }

    private func observeSummaries() {
        let scheduled = withObservationTracking {
            workspace.store.map { store in
                (store, workspace.summaries.inputs(in: store, unfiltered: true))
            }
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeSummaries() }
        }
        if let (store, inputs) = scheduled {
            workspace.summaries.update(inputs, in: store)
        }
    }

    func updateAttention() {
        let count = workspace.count
        let hideSurround = UserDefaults.standard.bool(forKey: "hideSurround")
        let enabled = restored && !hideSurround
        let hideCollapsed = !enabled || count.isZero
        let previewOnHover = UserDefaults.standard.object(forKey: "previewOnHover") as? Bool ?? true
        if !hideCollapsed {
            panel.panel.update(count)
        }
        panel.setAttention(hideCollapsed: hideCollapsed, hoverEnabled: enabled && previewOnHover)
    }

    func resetSurfaces() {
        settingsWindow.reset()
        panel.reset()
    }
}
