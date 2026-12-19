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
    private var generation = 0
    private var deferredCollapse = false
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
        host.wantsLayer = true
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
            if page == .setup || page.isReview {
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
        deferredCollapse = false
        panel.visiting = true
        if page != surface.page {
            surface.heavyAttachmentsReady = !page.isReview ||
                NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        }
        surface.navigate(page)
        position()
        panel.makeKeyAndOrderFront(nil)
        visibilityChanged()
        if page != .pairing, page != .setup, let controller = surface.workspace.notifications {
            Task {
                guard self.active, self.surface.page == page,
                      !self.surface.workspace.joining else { return }
                await controller.visitInbox()
            }
        }
    }

    func back() {
        visit(.inbox)
    }

    func dismiss(keyboard: Bool = false) {
        guard panel.attachedSheet == nil, detached?.attachedSheet == nil,
              surface.save() else { return }
        cancelHover()
        endDrag()
        if surface.detached {
            returnHost()
        }
        guard !deferredCollapse else { return }
        panel.visiting = false
        panel.relinquishKey()
        deferredCollapse = panel.isVisible && surface.page != .collapsed &&
            NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !deferredCollapse {
            surface.navigate(.collapsed)
        }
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
        deferredCollapse = false
        panel.visiting = false
        panel.relinquishKey()
        surface.reset()
        previous = nil
        screen = nil
        position()
    }

    func setHideCollapsed(_ hidden: Bool) {
        hideCollapsed = hidden
        if hidden, surface.page == .peek {
            dismiss()
        } else {
            position()
        }
    }

    func position() {
        guard let target = display() else {
            cancelHover()
            layout = nil
            generation += 1
            panel.orderOut(nil)
            finishCollapse()
            surface.trackReview(visible: false)
            return
        }
        let geometry = target.notch
        surface.constrained = geometry.constrained
        surface.attachedEar = surface.detached ? 0 :
            NotchGeometry.Body.expandedEar(flat: geometry.neck == nil)
        surface.measureCard(in: geometry)
        let next = surface.detached || deferredCollapse ? .collapsed : surface.body
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let updated = NotchLayout(mode: next, geometry: geometry,
                                  frame: targetFrame(for: next, geometry: geometry),
                                  hideCollapsed: hideCollapsed, displayID: target.displayID,
                                  reduced: reduced)
        if updated.hidden {
            cancelHover()
            guard panel.isVisible else { return }
        }
        let visible = panel.isVisible
        if visible, updated == layout {
            if panel.motion?.moving != true {
                surface.heavyAttachmentsReady = true
            }
            return
        }
        let prior = layout?.mode ?? .collapsed
        layout = updated
        generation += 1
        panel.didSettle = { [weak self, generation] in
            guard let self, generation == self.generation else { return }
            finishCollapse()
            surface.heavyAttachmentsReady = true
        }
        panel.animate(to: updated, host: surface.detached ? nil : host, from: prior)
        if panel.motion?.moving != true {
            surface.heavyAttachmentsReady = true
        }
        if !visible {
            visibilityChanged()
        }
    }

    private func finishCollapse() {
        guard deferredCollapse else { return }
        deferredCollapse = false
        surface.navigate(.collapsed)
    }
}

extension NotchPanelController {
    func drag(_ distance: CGFloat) {
        guard surface.selection != nil || surface.page == .inbox || surface.page == .setup,
              !surface.detached, !cancelled,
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
        outline?.setFrame(screen.notch.detached(setup: surface.page == .setup), display: true)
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

    private func preserveFocus(in window: NSWindow?) {
        guard surface.page == .setup, surface.workspace.setup.step == .projects else { return }
        if window?.firstResponder is NSTextView {
            surface.findProject.toggle()
        } else {
            surface.restoreProject = surface.focusedProject
        }
    }

    func detach() {
        guard !surface.detached,
              surface.selection != nil || surface.page == .inbox || surface.page == .setup,
              let screen = panel.screen,
              surface.save() else { return }
        let window = DetachedReviewWindow()
        window.delegate = self
        detached = window
        generation += 1
        panel.prepareDetach()
        surface.detached = true
        surface.heavyAttachmentsReady = true
        surface.pinned = false
        panel.visiting = false
        previous = nil
        self.screen = nil
        preserveFocus(in: panel)
        host.removeFromSuperview()
        host.alphaValue = 1
        window.contentView = host
        window.fit(on: screen, initial: true, setup: surface.page == .setup)
        if surface.page == .setup, let height = surface.measuredHeight {
            window.fitSetup(height)
        }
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
        preserveFocus(in: detached)
        returnHost()
        visit(surface.page)
    }

    func windowWillStartLiveResize(_ notification: Notification) {
        if notification.object as? NSWindow === detached {
            detached?.resized = true
        }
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
