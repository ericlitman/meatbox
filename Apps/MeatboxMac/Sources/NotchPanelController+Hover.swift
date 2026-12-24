import AppKit
import MeatboxCore

extension NotchPanelController {
    func targetFrame(for mode: NotchGeometry.Body, geometry: NotchGeometry) -> CGRect {
        if let visit = surface.attachedCard, mode != .collapsed {
            return geometry.frame(size: visit.size)
        }
        let frame = geometry.frame(for: mode)
        let adaptive = surface.page == .pairing || surface.page == .setup
        if adaptive, mode != .collapsed, let height = surface.measuredHeight {
            return geometry.frame(size: CGSize(width: frame.width, height: height))
        }
        return frame
    }

    func display(underPointer: NSScreen? = nil) -> NSScreen? {
        let screens = NSScreen.screens
        let pinned = screens.first { $0.displayID == screen?.displayID }
        guard let preferred = pinned ?? underPointer ?? NSScreen.working else { return nil }
        let result = preferred.notch.frame(for: .inbox).isEmpty
            ? screens.first { !$0.notch.frame(for: .inbox).isEmpty } : preferred
        if attachedOpen {
            screen = result
        }
        return result
    }

    func observePointer() {
        panel.hover = { [weak self] in self?.trackPointer() }
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        global = NSEvent.addGlobalMonitorForEvents(matching: clicks) { [weak self] _ in
            self?.outsideClick()
        }
        let moves: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseUp, .rightMouseUp, .otherMouseUp]
        pointer = NSEvent.addGlobalMonitorForEvents(matching: moves) { [weak self] event in
            self?.trackPointer(event)
        }
        let events = clicks.union(moves).union(.scrollWheel)
        local = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
            guard let self else { return event }
            if moves.contains(NSEvent.EventTypeMask(rawValue: 1 << event.type.rawValue)) {
                trackPointer(event)
            } else {
                interact(event)
            }
            return event
        }
    }

    private func interact(_ event: NSEvent) {
        let inside = event.window === panel && panel.bodyContains(event.locationInWindow)
        if event.type == .scrollWheel {
            guard event.momentumPhase.isEmpty,
                  event.scrollingDeltaX != 0 || event.scrollingDeltaY != 0 else { return }
        } else if !inside, hover.isOpen || event.window == nil || event.window === panel {
            outsideClick()
            return
        }
        guard inside, hover.isOpen else { return }
        cancelHover()
        if surface.visiting {
            visit(surface.page)
        }
    }

    private func trackPointer(_ event: NSEvent? = nil) {
        let point = NSEvent.mouseLocation
        let screens = NSScreen.screens
        let display = screens.first {
            let frame = $0.frame
            return point.x >= frame.minX && point.x < frame.maxX &&
                point.y > frame.minY && point.y <= frame.maxY
        }
        let showingMark = panel.isVisible && !hideCollapsed && !attachedOpen
        if showingMark, screens.count > 1, let display, panel.screen != display {
            position(underPointer: display)
        }
        let overBody = panel.isVisible && panel.updatePointer(at: point)
        var zone: UInt32?
        if let display, display.notch.hotZoneContains(point) {
            zone = display.displayID?.uint32Value
        } else if showingMark, overBody {
            zone = panel.screen?.displayID?.uint32Value
        }
        let startable = event?.type == .mouseMoved || event == nil && hover.isDwelling(in: zone)
        let ready = startable && hoverEnabled && NSEvent.pressedMouseButtons == 0 &&
            !attachedOpen && (!surface.detached || detachedWindowVisible) &&
            surface.workspace.coordinator?.locked != true
        apply(hover.pointer(zone: zone, overBody: overBody, ready: ready))
    }

    func cancelHover() {
        hover.reset()
        apply(.cancel)
    }

    private func apply(_ effect: NotchHover.Effect) {
        switch effect {
        case .none:
            break
        case let .wait(duration):
            hoverTask?.cancel()
            hoverTask = Task {
                try? await Task.sleep(for: duration)
                guard !Task.isCancelled else { return }
                trackPointer()
                guard !Task.isCancelled else { return }
                apply(hover.elapsed(detached: surface.detached))
            }
        case .cancel:
            hoverTask?.cancel()
            hoverTask = nil
            onNotchSettled?()
        case .dismiss:
            dismiss()
        case let .expand(display):
            expand(on: display)
        case .raise:
            cancelHover()
            raiseDetached()
        }
    }

    private func expand(on display: UInt32) {
        guard let target = NSScreen.screens
            .first(where: { $0.displayID?.uint32Value == display })
        else {
            cancelHover()
            return
        }
        screen = target
        let workspace = surface.workspace
        let page = workspace.count.isZero || workspace.store == nil
            ? surface.destination : .peek
        surface.heavyAttachmentsReady = false
        surface.navigate(page)
        position()
    }
}
