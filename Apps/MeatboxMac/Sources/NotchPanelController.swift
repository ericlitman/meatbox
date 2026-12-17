import AppKit
import MeatboxCore
import SwiftUI

@MainActor
final class NotchPanelController: NSObject, NSWindowDelegate {
    let surface: MacSurface
    let panel = NotchPanel()
    private let host: NSHostingView<MacInboxSplitView>
    private var screen: NSScreen?
    private var previous: NSRunningApplication?
    private var detached: DetachedReviewWindow?
    private var hoverTask: Task<Void, Never>?
    private var pendingVisit: MacSurface.Page?
    private var mode = NotchGeometry.Body.collapsed
    private var targetFrame: CGRect?
    private var layout: NotchGeometry?
    private var outline: NSWindow?
    private var dragging = false
    private var cancelled = false
    private var global: Any?
    private var local: Any?
    private var pointer: Any?

    init(workspace: MacWorkspace) {
        surface = MacSurface(workspace: workspace)
        host = NSHostingView(rootView: MacInboxSplitView(surface: surface))
        super.init()
        host.sizingOptions = []
        host.isHidden = true
        panel.body.addSubview(host)
        panel.mark.target = self
        panel.mark.action = #selector(resume)
        panel.delegate = self
        panel.body.hover = { [weak self] inside in self?.hover(inside) }
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        global = NSEvent.addGlobalMonitorForEvents(matching: clicks) { [weak self] _ in
            self?.outsideClick()
        }
        pointer = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in
            guard let self, mode == .collapsed, NSScreen.screens.count > 1,
                  panel.screen != NSScreen.working else { return }
            position()
        }
        local = NSEvent.addLocalMonitorForEvents(matching: clicks) { [weak self] event in
            if event.window == nil {
                self?.outsideClick()
            }
            return event
        }
    }

    var hostingWindow: NSWindow? {
        host.window
    }

    var active: Bool {
        surface.visiting && (surface.detached ? detached?.isKeyWindow == true : panel.isKeyWindow)
    }

    func displayChanged() {
        if let detached, let display = detached.screen ?? NSScreen.working {
            detached.fit(on: display)
        }
        activeAppChanged()
    }

    func activeAppChanged() {
        if !NSApp.isActive, previous != NSWorkspace.shared.frontmostApplication {
            previous = nil
        }
        position()
        visibilityChanged()
    }

    func outsideClick() {
        guard panel.visiting, panel.attachedSheet == nil, NSApp.modalWindow == nil,
              !dragging, !surface.workspace.joining else { return }
        dismiss()
    }

    @objc func resume() {
        if let detached {
            NSApp.activate()
            detached.makeKeyAndOrderFront(nil)
        } else {
            visit(surface.destination)
        }
    }

    func visit(_ page: MacSurface.Page) {
        guard panel.attachedSheet == nil, detached?.attachedSheet == nil else {
            pendingVisit = page
            return
        }
        guard detached != nil || display() != nil, surface.save() else { return }
        hoverTask?.cancel()
        cancelDrag()
        if let detached {
            if case .review = page {
                surface.navigate(page)
                NSApp.activate()
                detached.makeKeyAndOrderFront(nil)
                visibilityChanged()
                return
            }
            returnHost()
        }
        if !panel.visiting {
            previous = NSWorkspace.shared.frontmostApplication
            if surface.page == .collapsed {
                screen = NSScreen.working
            }
        }
        panel.visiting = true
        surface.navigate(page)
        position()
        panel.makeKeyAndOrderFront(nil)
        visibilityChanged()
        if page != .pairing, let controller = surface.workspace.notifications {
            Task {
                guard self.active, !self.surface.workspace.joining else { return }
                await controller.visitInbox()
            }
        }
    }

    func back() {
        visit(surface.inbox)
    }

    func dismiss(keyboard: Bool = false) {
        guard panel.attachedSheet == nil, detached?.attachedSheet == nil,
              surface.save() else { return }
        hoverTask?.cancel()
        endDrag()
        if surface.detached {
            returnHost()
        }
        panel.visiting = false
        panel.relinquishKey()
        panel.fadeOut(host)
        surface.navigate(.collapsed)
        screen = nil
        position()
        if keyboard, let previous, NSApp.isActive, !previous.isActive {
            previous.activate()
        }
        previous = nil
    }

    func reset() {
        hoverTask?.cancel()
        pendingVisit = nil
        endDrag()
        if surface.detached {
            returnHost()
        }
        surface.reset()
        panel.visiting = false
        panel.relinquishKey()
        previous = nil
        screen = nil
        position()
    }

    private func hover(_ inside: Bool) {
        hoverTask?.cancel()
        guard !surface.visiting, !inside ||
            UserDefaults.standard.object(forKey: "previewOnHover") as? Bool != false else { return }
        hoverTask = Task {
            if inside, surface.page == .collapsed, NSEvent.pressedMouseButtons == 0 {
                try? await Task.sleep(for: .milliseconds(220))
                guard !Task.isCancelled, NSEvent.pressedMouseButtons == 0,
                      panel.frame.contains(NSEvent.mouseLocation) else { return }
                screen = panel.screen
                surface.navigate(.peek)
                position()
            } else if !inside, surface.page != .collapsed {
                try? await Task.sleep(for: .milliseconds(180))
                guard !Task.isCancelled,
                      !panel.frame.contains(NSEvent.mouseLocation) else { return }
                dismiss()
            }
        }
    }

    func position() {
        guard let target = display() else {
            panel.animation?.cancel()
            panel.hideDecoration()
            panel.orderOut(nil)
            surface.trackReview(visible: false)
            return
        }
        let next = surface.detached ? .collapsed : surface.body
        if next == .collapsed, UserDefaults.standard.bool(forKey: "hideSurround") {
            panel.animation?.cancel()
            panel.hideDecoration()
            panel.orderOut(nil)
            mode = .collapsed
            return
        }
        let geometry = target.notch
        var frame = geometry.frame(for: next)
        if surface.page == .pairing, !surface.detached, let height = surface.measuredHeight {
            frame = geometry.frame(size: CGSize(width: frame.width, height: height))
        }
        if next == mode, panel.isVisible, geometry == layout, frame == targetFrame {
            return
        }
        let detail = geometry.frame(for: .detail)
        surface.projectInsets = next == .wide ? EdgeInsets(
            top: 0, leading: detail.minX - frame.minX, bottom: 0, trailing: frame.maxX - detail.maxX
        ) : EdgeInsets()
        targetFrame = frame
        surface.constrained = geometry.constrained
        let prior = mode
        mode = next
        layout = geometry
        if !surface.detached, next != .collapsed {
            host.frame = CGRect(origin: .zero, size: frame.size)
            host.isHidden = false
        }
        panel.mark.isHidden = next != .collapsed
        panel.animate(to: frame, geometry: geometry, host: surface.detached ? nil : host,
                      from: prior, mode: next)
        if !panel.isVisible {
            panel.orderFrontRegardless()
            visibilityChanged()
        }
    }

    private func display() -> NSScreen? {
        let screens = NSScreen.screens
        let pinned = screens.first { $0.displayID == screen?.displayID }
        guard let preferred = pinned ?? NSScreen.working else { return nil }
        let result = preferred.notch.frame(for: .inbox).isEmpty
            ? screens.first { !$0.notch.frame(for: .inbox).isEmpty } : preferred
        if panel.visiting || surface.body == .peek {
            screen = result
        }
        return result
    }
}

extension NotchPanelController {
    func drag(_ distance: CGFloat) {
        guard surface.selection != nil || surface.page == .inbox, !surface.detached, !cancelled,
              let screen = panel.screen else { return }
        dragging = true
        guard distance >= 48 else {
            outline?.orderOut(nil)
            return
        }
        if outline == nil {
            let preview = NSWindow(contentRect: .zero, styleMask: .borderless,
                                   backing: .buffered, defer: true)
            preview.ignoresMouseEvents = true
            preview.backgroundColor = .clear
            preview.isOpaque = false
            preview.hasShadow = false
            preview.contentView?.wantsLayer = true
            preview.contentView?.layer?.borderColor = NSColor.controlAccentColor.cgColor
            preview.contentView?.layer?.borderWidth = 2
            preview.contentView?.layer?.cornerRadius = 14
            outline = preview
        }
        outline?.setFrame(screen.notch.detached(), display: true)
        outline?.orderFrontRegardless()
    }

    func finishDrag(_ distance: CGFloat) {
        let detaching = dragging && !cancelled && distance >= 48
        endDrag()
        if detaching {
            detach()
        }
    }

    private func endDrag() {
        outline?.orderOut(nil)
        dragging = false
        cancelled = false
    }

    @discardableResult
    func cancelDrag() -> Bool {
        guard dragging else { return false }
        outline?.orderOut(nil)
        cancelled = true
        return true
    }

    func detach() {
        guard !surface.detached, surface.selection != nil || surface.page == .inbox,
              let screen = panel.screen,
              surface.save() else { return }
        let window = DetachedReviewWindow()
        window.delegate = self
        detached = window
        surface.detached = true
        surface.pinned = false
        panel.visiting = false
        previous = nil
        self.screen = nil
        host.removeFromSuperview()
        host.alphaValue = 1
        window.contentView = host
        window.fit(on: screen, initial: true)
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        position()
    }

    func pin(_ pinned: Bool) {
        detached?.level = pinned ? .floating : .normal
    }

    private func returnHost() {
        guard let detached else { return }
        screen = detached.screen
        detached.delegate = nil
        detached.contentView = nil
        detached.close()
        self.detached = nil
        surface.detached = false
        host.isHidden = true
        host.autoresizingMask = []
        panel.body.addSubview(host)
    }

    func reattach() {
        guard surface.detached, detached?.attachedSheet == nil, surface.save() else { return }
        returnHost()
        visit(surface.page)
    }

    func windowShouldClose(_: NSWindow) -> Bool {
        dismiss()
        return false
    }

    func visibilityChanged() {
        let visible = detached.map { !$0.isMiniaturized && NSApp.isActive } ?? attachedInFocus
        surface.trackReview(visible: visible)
    }

    private var attachedInFocus: Bool {
        panel.visiting && (panel.isKeyWindow || panel.attachedSheet?.isKeyWindow == true
            || NSApp.modalWindow?.isKeyWindow == true)
    }

    func windowDidBecomeKey(_: Notification) {
        visibilityChanged()
    }

    func windowDidResignKey(_ notification: Notification) {
        let window = notification.object as? NSWindow
        Task {
            if window === panel, NSApp.keyWindow == nil {
                outsideClick()
            }
            visibilityChanged()
        }
    }

    func windowDidEndSheet(_: Notification) {
        Task {
            visibilityChanged()
            guard let page = pendingVisit else { return }
            pendingVisit = nil
            visit(page)
        }
    }

    func windowDidMiniaturize(_: Notification) {
        surface.trackReview(visible: false)
    }

    func windowDidDeminiaturize(_: Notification) {
        visibilityChanged()
    }
}
