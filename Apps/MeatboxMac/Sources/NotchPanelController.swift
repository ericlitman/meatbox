import AppKit
import MeatboxCore
import SwiftUI

@MainActor
final class NotchPanelController: NSObject, NSWindowDelegate {
    let surface: MacSurface
    let panel = NotchPanel()
    private let host: NSHostingView<NotchContent>
    var screen: NSScreen?
    private var previous: NSRunningApplication?
    private var detached: DetachedReviewWindow?
    var hoverTask: Task<Void, Never>?
    private var pendingVisit: MacSurface.Page?
    private var layout: NotchLayout?
    private(set) var hideCollapsed = true
    var hoverExpanded = false
    private var outline: NSWindow?
    private var dragging = false
    private var cancelled = false
    var global: Any?
    var local: Any?
    var pointer: Any?

    init(workspace: MacWorkspace) {
        surface = MacSurface(workspace: workspace)
        host = NSHostingView(rootView: NotchContent(surface: surface))
        super.init()
        host.sizingOptions = []
        host.isHidden = true
        panel.body.addSubview(host)
        panel.mark.target = self
        panel.mark.action = #selector(resume)
        panel.delegate = self
        observePointer()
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
        guard panel.visiting || surface.page == .peek, panel.attachedSheet == nil,
              NSApp.modalWindow == nil,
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
        cancelHover()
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
        if page != surface.page {
            panel.fadeOut(host, closing: page == .inbox && surface.selection != nil)
        }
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
        cancelHover()
        endDrag()
        if surface.detached {
            returnHost()
        }
        panel.visiting = false
        panel.relinquishKey()
        panel.fadeOut(host, closing: true)
        surface.navigate(.collapsed)
        screen = nil
        position()
        if keyboard, let previous, NSApp.isActive, !previous.isActive {
            previous.activate()
        }
        previous = nil
    }

    func reset() {
        cancelHover()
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

    func position(hideCollapsed: Bool? = nil) {
        if let hideCollapsed {
            self.hideCollapsed = hideCollapsed
            if hideCollapsed, surface.page == .peek {
                dismiss()
                return
            }
        }
        guard let target = display() else {
            cancelHover()
            layout = nil
            panel.orderOut(nil)
            surface.trackReview(visible: false)
            return
        }
        let next = surface.detached ? .collapsed : surface.body
        let hide = next == .collapsed && self.hideCollapsed
        let geometry = target.notch
        surface.constrained = geometry.constrained
        surface.attachedEar = surface.detached || geometry.neck == nil ? 0 : 10
        if hide {
            cancelHover()
            guard panel.isVisible else { return }
        }
        let frame = targetFrame(for: next, geometry: geometry)
        let updated = NotchLayout(mode: next, geometry: geometry, frame: frame,
                                  hoverExpanded: hoverExpanded, hideCollapsed: self.hideCollapsed)
        let visible = panel.isVisible
        if visible, updated == layout {
            return
        }
        let prior = layout?.mode ?? .collapsed
        layout = updated
        panel.animate(to: updated, host: surface.detached ? nil : host, from: prior)
        if !visible {
            visibilityChanged()
        }
    }

    private func targetFrame(for mode: NotchGeometry.Body, geometry: NotchGeometry) -> CGRect {
        let frame = geometry.frame(for: mode)
        if mode == .collapsed, hoverExpanded {
            return geometry.frame(size: CGSize(width: frame.width + 4, height: frame.height + 2))
        }
        if surface.page == .pairing, !surface.detached, let height = surface.measuredHeight {
            return geometry.frame(size: CGSize(width: frame.width, height: height))
        }
        return frame
    }

    private func display() -> NSScreen? {
        let screens = NSScreen.screens
        let pinned = screens.first { $0.displayID == screen?.displayID }
        guard let preferred = pinned ?? NSScreen.working else { return nil }
        let result = preferred.notch.frame(for: .inbox).isEmpty
            ? screens.first { !$0.notch.frame(for: .inbox).isEmpty } : preferred
        if panel.visiting || surface.page == .peek {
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
