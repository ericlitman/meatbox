import AppKit
import MeatboxCore

extension NotchPanelController {
    func targetFrame(for mode: NotchGeometry.Body, geometry: NotchGeometry) -> CGRect {
        if let visit = surface.attachedCard, mode != .collapsed {
            return geometry.frame(size: visit.size)
        }
        let frame = geometry.frame(for: mode)
        if mode == .collapsed, hoverExpanded, !hideCollapsed {
            return geometry.frame(size: CGSize(width: frame.width + 4, height: frame.height + 2))
        }
        let adaptive = surface.page == .pairing || surface.page == .setup
        if adaptive, mode != .collapsed, let height = surface.measuredHeight {
            return geometry.frame(size: CGSize(width: frame.width, height: height))
        }
        return frame
    }

    func display() -> NSScreen? {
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

    func observePointer() {
        panel.hover = { [weak self] inside in self?.hover(inside) }
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        global = NSEvent.addGlobalMonitorForEvents(matching: clicks) { [weak self] _ in
            self?.outsideClick()
        }
        let moves: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseUp, .rightMouseUp, .otherMouseUp]
        pointer = NSEvent.addGlobalMonitorForEvents(matching: moves) { [weak self] _ in
            guard let self, panel.isVisible else { return }
            panel.updatePointer()
            guard !hideCollapsed,
                  surface.page == .collapsed || surface.detached,
                  NSScreen.screens.count > 1, panel.screen != NSScreen.working else { return }
            cancelHover()
            position()
        }
        let events = clicks.union(moves)
        local = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
            guard let self else { return event }
            if moves.contains(NSEvent.EventTypeMask(rawValue: 1 << event.type.rawValue)) {
                if panel.isVisible {
                    panel.updatePointer()
                }
                return event
            }
            let margin = event.window === panel && !panel.bodyContains(event.locationInWindow)
            if event.window == nil || margin {
                outsideClick()
            }
            if hoverExpanded {
                cancelHover()
                position()
            }
            return event
        }
    }

    func cancelHover() {
        hoverTask?.cancel()
        hoverTask = nil
        hoverExpanded = false
    }

    private func hover(_ inside: Bool) {
        cancelHover()
        guard panel.isVisible, !hideCollapsed, !surface.visiting else { return }
        if surface.page == .collapsed {
            hoverExpanded = inside && NSEvent.pressedMouseButtons == 0 &&
                UserDefaults.standard.object(forKey: "previewOnHover") as? Bool != false
            position()
            guard hoverExpanded else { return }
            hoverTask = Task {
                try? await Task.sleep(for: .milliseconds(220))
                guard !Task.isCancelled, panel.isVisible, !hideCollapsed,
                      surface.page == .collapsed else { return }
                hoverExpanded = false
                let overBody = panel.bodyContainsScreenPoint(NSEvent.mouseLocation)
                if NSEvent.pressedMouseButtons == 0, overBody {
                    screen = panel.screen
                    surface.navigate(.peek)
                    surface.heavyAttachmentsReady = false
                }
                position()
            }
        } else if !inside {
            hoverTask = Task {
                try? await Task.sleep(for: .milliseconds(180))
                guard !Task.isCancelled, surface.page == .peek,
                      !panel.bodyContainsScreenPoint(NSEvent.mouseLocation) else { return }
                dismiss()
            }
        }
    }
}
