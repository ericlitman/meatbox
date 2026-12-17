import AppKit
import MeatboxCore
import SwiftUI

struct NotchLayout: Equatable {
    let mode: NotchGeometry.Body
    let geometry: NotchGeometry
    let frame: CGRect
    let hideCollapsed: Bool

    var hidden: Bool {
        mode == .collapsed && hideCollapsed
    }
}

struct NotchMotion {
    struct State {
        var rect: CGRect
        var shape: NotchShapeState
        var velocity = CGSize.zero
        var progressVelocity: CGFloat = 0
        var opacity: CGFloat = 1
        var content: CGFloat = 0
        var slide: CGFloat = 0
    }

    let geometry: NotchGeometry
    let start: State
    let target: State
    let hideAtSettle: Bool
    var began = CACurrentMediaTime()
    private let spring: Spring
    private let reduced: Bool
    private let delta: CGSize
    private let duration: TimeInterval
    private let delay: TimeInterval
    private let fade: TimeInterval

    static func fadeDuration(closing: Bool, reduced: Bool) -> TimeInterval {
        reduced ? 0.1 : (closing ? 0.116 : 0.144)
    }

    init(
        from current: State, to layout: NotchLayout, prior: NotchGeometry.Body, reduced: Bool
    ) {
        let mode = layout.mode
        let rect = layout.frame
        geometry = layout.geometry
        self.reduced = reduced
        hideAtSettle = layout.hidden
        let closing = mode == .collapsed
        let shape = NotchShapeState(mode, flat: geometry.neck == nil)
        target = State(rect: rect, shape: shape, opacity: layout.hidden ? 0 : 1,
                       content: closing ? 0 : 1, slide: closing && !reduced ? 4 : 0)
        var origin = current
        if reduced {
            origin.rect = rect
            origin.shape = shape
            origin.velocity = .zero
            origin.progressVelocity = 0
            origin.slide = 0
        } else if !closing, current.content == 0 {
            origin.slide = 6
        }
        start = origin
        spring = mode.spring(from: prior)
        delta = CGSize(
            width: rect.width - origin.rect.width,
            height: rect.height - origin.rect.height
        )
        delay = reduced ? 0 : (closing ? 0.012 : 0.026)
        fade = Self.fadeDuration(closing: closing, reduced: reduced)
        let moving = !reduced && (origin.rect != rect || origin.shape != shape)
        let settling = moving ? max(
            spring.settlingDuration(target: delta.animatableData, epsilon: 0.001),
            spring.settlingDuration(target: 1.0, epsilon: 0.001)
        ) : 0
        duration = max(settling, delay + fade)
    }

    func sample(at time: TimeInterval) -> State? {
        let elapsed = max(0, time - began)
        guard elapsed < duration else { return nil }
        var state = start
        if !reduced {
            let distance = spring.value(target: delta.animatableData,
                                        initialVelocity: start.velocity.animatableData,
                                        time: elapsed)
            state.velocity.animatableData = spring.velocity(
                target: delta.animatableData, initialVelocity: start.velocity.animatableData,
                time: elapsed
            )
            var size = start.rect.size
            size.animatableData += distance
            let envelope = start.rect.union(target.rect)
            size.width = min(
                envelope.width,
                max(min(start.rect.width, target.rect.width), size.width)
            )
            size.height = min(
                envelope.height,
                max(min(start.rect.height, target.rect.height), size.height)
            )
            state.rect = geometry.frame(size: size)
            let progress = spring.value(
                target: 1, initialVelocity: start.progressVelocity, time: elapsed
            )
            state.progressVelocity = spring.velocity(
                target: 1, initialVelocity: start.progressVelocity, time: elapsed
            )
            state.shape = start.shape.interpolated(
                to: target.shape, progress: progress, size: state.rect.size
            )
        }
        let fraction = min(1, max(0, (elapsed - delay) / fade))
        let blend = fraction * fraction * (3 - 2 * fraction)
        state.content += (target.content - start.content) * blend
        state.opacity += (target.opacity - start.opacity) * blend
        state.slide += (target.slide - start.slide) * blend
        return state
    }
}

private extension NotchGeometry.Body {
    func spring(from prior: Self) -> Spring {
        switch (prior, self) {
        case (.collapsed, .collapsed): Spring(response: 0.14, dampingRatio: 1)
        case (_, .collapsed): Spring(response: 0.23, dampingRatio: 1)
        case (_, .peek): Spring(response: 0.28, dampingRatio: 0.94)
        case (.collapsed, _), (.peek, _): Spring(response: 0.36, dampingRatio: 0.90)
        default: Spring(response: 0.32, dampingRatio: 0.94)
        }
    }
}

extension NotchPanel {
    func startLink() {
        guard let contentView else { return }
        let link = contentView.displayLink(target: self, selector: #selector(tick(_:)))
        motion?.began = CACurrentMediaTime()
        driver = link
        link.add(to: .main, forMode: .common)
    }

    func stopLink() {
        driver?.invalidate()
        driver = nil
        motion = nil
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard link === driver, let motion else { return }
        if let state = motion.sample(at: link.targetTimestamp) {
            draw(state, geometry: motion.geometry)
        } else {
            stopLink()
            if motion.hideAtSettle {
                orderOut(nil)
            } else {
                settle(motion)
            }
        }
    }
}
