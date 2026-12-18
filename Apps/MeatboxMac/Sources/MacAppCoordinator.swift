import AppKit
import MeatboxCore
import SwiftUI
@preconcurrency import UserNotifications

@MainActor
final class MacAppCoordinator: NSObject, NSApplicationDelegate {
    let workspace = MacWorkspace()
    lazy var panel = NotchPanelController(workspace: workspace)
    private lazy var status = StatusItemController(coordinator: self)
    lazy var settingsWindow = MacSettingsWindow(coordinator: self)
    private var restored = false
    private(set) var locked = false
    private var monitor: Any?
    private var updates: Task<Void, Never>?
    private var links: [URL] = []
    private var routing = 0

    func applicationDidFinishLaunching(_: Notification) {
        if Bundle.main.bundleURL.pathExtension == "app" {
            workspace.alerts = AppleNotificationCenter(UNUserNotificationCenter.current()) {
                NSApplication.shared.registerForRemoteNotifications()
            }
        }
        workspace.coordinator = self
        workspace.shortcut.invoke = { [weak self] in self?.togglePanel() }
        workspace.shortcut.register(workspace.shortcut.letter)
        observeDisplays()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return keyDown(event)
        }
        observeAttention()
        followRoutes()
        updates = Task {
            let endpoints = workspace.preview ? nil : ServerDiscovery.bonjour()
            async let _: Void = workspace.browse(endpoints)
            await workspace.start()
            restored = true
            updateAttention()
            openQueuedLinks()
            await workspace.refresh()
            if !workspace.preview, workspace.store == nil, !panel.surface.visiting {
                openInbox()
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
        workspace.approval.stop()
        workspace.helper.quit()
        workspace.shortcut.stop()
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    func application(_: NSApplication, open urls: [URL]) {
        for url in urls where url.scheme == "meatbox" {
            if !restored {
                links.append(url)
            } else if url.host == "pair" {
                guard !workspace.preview else { continue }
                if workspace.joining {
                    links.append(url)
                    continue
                }
                workspace.pairingLink = url.absoluteString
                panel.visit(.pairing)
            } else if let account = workspace.current {
                if let id = try? InboxActionController.resolve(url, account: account.id) {
                    routing += 1
                    let generation = routing
                    if workspace.store?.cache.requests[id] != nil {
                        open(id)
                        Task { await workspace.refresh() }
                    } else {
                        Task {
                            await workspace.refresh()
                            guard routing == generation, workspace.current?.id == account.id
                            else { return }
                            open(id)
                        }
                    }
                } else if workspace.accounts.contains(where: {
                    (try? InboxActionController.resolve(url, account: $0.id)) != nil
                }) {
                    links.append(url)
                }
            } else {
                links.append(url)
            }
        }
    }

    func openQueuedLinks() {
        guard restored else { return }
        let pending = links
        links = []
        application(NSApp, open: pending)
    }

    @objc func openInbox() {
        panel.visit(panel.surface.inbox)
    }

    private func open(_ id: RequestId) {
        guard workspace.store?.cache.requests[id] != nil else {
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
        }
        panel.visibilityChanged()
        if locked, !panel.surface.visiting {
            panel.dismiss()
        }
    }

    func applicationDidResignActive(_: Notification) {
        workspace.approval.stop()
        panel.visibilityChanged()
    }

    func applicationDidBecomeActive(_: Notification) {
        Task { await workspace.helper.reconcile(); await workspace.updateT3(.refresh) }
        workspace.monitorApprovals()
        panel.visibilityChanged()
        if !workspace.joining, let controller = workspace.notifications {
            Task { await controller.reconnect() }
        }
    }
}

extension MacAppCoordinator {
    private func observeAttention() {
        withObservationTracking {
            _ = workspace.count
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeAttention() }
        }
        updateAttention()
    }

    func updateAttention() {
        let count = workspace.count
        let hideSurround = UserDefaults.standard.bool(forKey: "hideSurround")
        let hide = hideSurround || !restored || count.isZero
        status.update(count, showCount: hideSurround)
        if !hide {
            panel.panel.update(count)
        }
        panel.setHideCollapsed(hide)
    }

    func resetSurfaces() {
        settingsWindow.reset()
        panel.reset()
    }
}

extension MacAppCoordinator {
    private var activeSurface: MacSurface? {
        panel.active ? panel.surface : nil
    }

    @objc func refresh() {
        Task { await workspace.refreshManually() }
    }

    @objc func sendAnswer() {
        guard let window = NSApp.keyWindow, !window.composing, !window.webEditing,
              window.attachedSheet == nil,
              NSApp.currentEvent?.type != .keyDown || NSApp.currentEvent?.isARepeat != true
        else { return }
        activeSurface?.submit?()
    }

    private func selectChoice(_ ordinal: Int, on surface: MacSurface) -> Bool {
        guard let id = surface.selection, let store = workspace.store,
              store.editOwners[id] == surface.id,
              let request = store.cache.requests[id], case let .choice(spec) = request.interaction,
              let review = try? workspace.review(request, in: store) else { return false }
        let editor = MacEditor(review: review, surface: surface)
        let ids = editor.visual ? review.choiceOrder : spec.orderedChoices.map(\.id)
        guard editor.writable, ids.indices.contains(ordinal - 1) else { return false }
        editor.choose(ids[ordinal - 1])
        return true
    }

    private func keyDown(_ event: NSEvent) -> NSEvent? {
        guard let window = event.window, window.attachedSheet == nil, !window.webEditing,
              let surface = activeSurface,
              event.window === NSApp.keyWindow else { return event }
        let editing = window.firstResponder is NSTextInputClient
        if event.isARepeat, !editing, [36, 49, 76].contains(event.keyCode) {
            return nil
        }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let inbox = surface.page == .inbox ||
            (surface.detached && surface.sidebar &&
                window.contentLayoutRect.width >= NotchContent.splitWidth)
        if inbox, modifiers == .command, event.charactersIgnoringModifiers == "f" {
            surface.searching = true
            return nil
        }
        let paste = modifiers == .command && event.charactersIgnoringModifiers == "v"
        if paste, !event.isARepeat, !window.composing, pasteImage(on: surface) {
            return nil
        }
        if event.keyCode == 36, modifiers == .command {
            if !event.isARepeat, !window.composing {
                surface.submit?()
            }
            return nil
        }
        let digit = modifiers.isEmpty ? event.characters.flatMap { Int($0) } : nil
        if !editing, !event.isARepeat, let digit, selectChoice(digit, on: surface) {
            return nil
        }
        guard event.keyCode == 53, !window.composing else { return event }
        return event.isARepeat ? nil : escape(event, on: surface)
    }

    private func pasteImage(on surface: MacSurface) -> Bool {
        let board = NSPasteboard.general
        guard let id = surface.selection, let request = workspace.store?.cache.requests[id],
              [.choice, .response].contains(InteractionKind(request.interaction)),
              let editor = workspace.activeEditor(for: request, surface: surface), editor.writable,
              board.availableType(from: [.string, .fileURL]) == nil,
              let image = board.data(forType: .png) ?? board.data(forType: .tiff).flatMap({
                  NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:])
              })
        else { return false }
        editor.shelf.paste(image)
        return true
    }

    private func escape(_ event: NSEvent, on surface: MacSurface) -> NSEvent? {
        if panel.cancelDrag() {
            return nil
        }
        let filtered = workspace.store?.filter.search.isEmpty == false
        if surface.searching || surface.page == .inbox && filtered {
            workspace.store?.filter.search = ""
            surface.searching = false
        } else if let field = event.window?.firstResponder as? NSTextView, field.isEditable {
            event.window?.makeFirstResponder(nil)
        } else if surface.detached {
            panel.dismiss(keyboard: true)
        } else if surface.selection != nil {
            panel.back()
        } else {
            panel.dismiss(keyboard: true)
        }
        return nil
    }
}
