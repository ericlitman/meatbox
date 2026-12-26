import AppKit
import MeatboxCore
import SwiftUI
@preconcurrency import UserNotifications

// swiftlint:disable file_length

@MainActor
final class MacAppCoordinator: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    let workspace = MacWorkspace()
    lazy var panel = NotchPanelController(workspace: workspace)
    lazy var settingsWindow = MacSettingsWindow(coordinator: self)
    private let aboutWindow = AboutWindow()
    private var restored = false
    private(set) var locked = false
    private var monitor: Any?
    private var updates: Task<Void, Never>?
    private var links: [URL] = []
    private var routing = 0
    private var activeRoutes = 0
    private(set) var updater: MacUpdaterController?

    override init() {
        super.init()
        updater = MacUpdaterController.make(preview: workspace.preview) { [weak self] in
            self?.updateIdleState() ?? MacUpdateIdleState()
        }
        workspace.updater = updater
    }

    func applicationDidFinishLaunching(_: Notification) {
        workspace.coordinator = self
        let silentRelaunch = UserDefaults.standard.bool(forKey: "silentUpdateRelaunch")
        UserDefaults.standard.removeObject(forKey: "silentUpdateRelaunch")
        NSApp.setActivationPolicy(.regular)
        let loginLaunch = NSAppleEventManager.shared().currentAppleEvent?
            .paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?
            .enumCodeValue == OSType(keyAELaunchedAsLogInItem)
        if !silentRelaunch, !loginLaunch, !SetupFixtures.enabled {
            comeForwardAfterLaunch()
        }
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
            }
        }
        workspace.shortcut.invoke = { [weak self] in self?.followShortcut() }
        workspace.shortcut.register(workspace.shortcut.letter)
        observeDisplays()
        observeAttention()
        observeSummaries()
        followRoutes()
        panel.onNotchSettled = { [weak self] in self?.updater?.scheduleIdleCheck() }
        updater?.start()
        updates = Task {
            await workspace.start()
            restored = true
            updater?.scheduleIdleCheck()
            updateAttention()
            openQueuedLinks()
            if workspace.preview || workspace.store == nil {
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
                    self.follow(route)
                }
                self.followRoutes()
            }
        }
    }

    private func follow(_ route: NotificationRoute) {
        routing += 1
        switch route {
        case .review, .receipt:
            guard workspace.store != nil else { return }
            show(route)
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

    /// macOS ignores activate() from an app that launched with LSUIElement, but honours a request
    /// to open it. The open event replaces the default reopen event, which would show the inbox.
    private func comeForwardAfterLaunch() {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.appleEvent = NSAppleEventDescriptor(
            eventClass: AEEventClass(kCoreEventClass),
            eventID: AEEventID(kAEOpenApplication),
            targetDescriptor: nil,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        NSWorkspace.shared.openApplication(
            at: Bundle.main.bundleURL, configuration: configuration
        )
    }

    func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows _: Bool) -> Bool {
        panel.reopen()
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
        if !restored || workspace.joining || workspace.switching {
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
        if workspace.current?.id == account {
            let request = workspace.store?.cache.requests[id]
            if request?.authority.recipientId == account, request?.revision.state != .staged {
                open(id, expectedAccount: account, activateApp: true)
                Task { await workspace.refresh() }
                return
            }
        } else if !workspace.accounts.contains(where: { $0.id == account }) {
            return unavailableLink("This link is for an account that isn’t paired on this Mac.")
        }
        Task {
            activeRoutes += 1
            defer {
                activeRoutes -= 1
                updater?.scheduleIdleCheck()
            }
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
              expectedAccount == nil || current == expectedAccount,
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

    @objc func previousCard() {
        panel.step(-1)
    }

    @objc func nextCard() {
        panel.step(1)
    }

    @objc func closeWindow() {
        if panel.active {
            panel.dismiss(keyboard: true)
        } else if let sheet = NSApp.keyWindow, sheet.sheetParent != nil {
            sheet.performClose(nil)
        } else if aboutWindow.isKey {
            aboutWindow.close()
        } else {
            settingsWindow.close()
        }
    }

    @objc func about() {
        if panel.surface.visiting, !panel.surface.detached {
            panel.dismiss()
        }
        aboutWindow.open()
    }

    @objc func settings() {
        guard !SetupFixtures.enabled else { return }
        settingsWindow.open()
    }

    @objc func checkForUpdates() {
        updater?.checkForUpdates { panel.surface.save() }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(checkForUpdates): updater?.canInvokeCheck ?? false
        case #selector(previousCard): canStepFromKeyboard(-1)
        case #selector(nextCard): canStepFromKeyboard(1)
        default: true
        }
    }

    private func canStepFromKeyboard(_ offset: Int) -> Bool {
        panel.active && panel.hostingWindow?.webEditing != true && panel.canStep(offset)
    }

    func updateIdleState() -> MacUpdateIdleState {
        let hasVisibleOtherWindow = NSApp.windows.contains { window in
            window.isVisible && !NotchPanel.isDecorationWindow(window) &&
                window !== panel.panel && !settingsWindow.owns(window)
        }
        return MacUpdateIdleState(
            restored: restored,
            notchCollapsed: panel.surface.page == .collapsed,
            notchSettled: panel.isSettled,
            detachedWindowOpen: panel.detachedWindowVisible,
            settingsWindowOpen: settingsWindow.isOpen,
            otherWindowOrSheetOpen: panel.panel.attachedSheet != nil || NSApp.modalWindow != nil ||
                hasVisibleOtherWindow,
            answerInProgress: workspace.reviews.values.contains {
                $0.busy || $0.replyFiles.importing > 0
            },
            setupInProgress: workspace.setup.inProgress || workspace.bootstrap != nil ||
                workspace.t3Integration.operating || workspace.switching,
            pairingInProgress: workspace.joining || workspace.approval.request != nil ||
                settingsWindow.showingCode || workspace.setup.showingCode ||
                workspace.setup.approving != nil,
            navigationInProgress: !links.isEmpty || activeRoutes > 0 ||
                workspace.notifications?.route != nil
        )
    }

    func followShortcut() {
        let action = MacShortcutAction.resolve(
            page: panel.surface.page.shortcut,
            hasPeekedCard: panel.surface.peek != nil,
            inUse: panel.active || panel.panel.visiting,
            sheetAttached: panel.sheetAttached
        )
        switch action {
        case .openPeeked: openPeek()
        case .backToInbox: panel.back()
        case .dismiss: panel.dismiss(keyboard: true)
        case .resume: panel.resume()
        case .ignore: break
        }
    }

    func openPeek() {
        guard let store = workspace.store, let (rows, index) = panel.surface.peek,
              (try? store.request(for: rows[index])) != nil else { return openInbox() }
        panel.visit(.review(rows[index].id))
    }

    @objc private func wake() {
        displaysChanged()
        workspace.wake()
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
        guard !workspace.joining else { return }
        if restored, workspace.store?.refreshing != true {
            Task { await workspace.refresh() }
        }
        if let controller = workspace.notifications {
            Task { await controller.reconnect() }
        }
    }
}

extension MacAppCoordinator {
    func application(_: NSApplication, didReceiveRemoteNotification userInfo: [String: Any]) {
        Task {
            let event = NotificationEvent(userInfo: userInfo).flatMap {
                $0.accountId == workspace.current?.id ? $0 : nil
            }
            await workspace.refresh(for: event)
        }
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
