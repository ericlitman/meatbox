import AppKit
import MeatboxCore
import SwiftUI

struct NotchLayout: Equatable {
    let mode: NotchGeometry.Body
    let geometry: NotchGeometry
    let frame: CGRect
    let hideCollapsed: Bool
    let displayID: NSNumber?
    let reduced: Bool

    var hidden: Bool {
        mode == .collapsed && hideCollapsed
    }
}

struct NotchMotion {
    struct State {
        var size: CGSize
        var shape: NotchShapeState
        var velocity = CGSize.zero
        var earVelocity: CGFloat = 0
        var bottomVelocity: CGFloat = 0
        var topVelocity: CGFloat = 0
        var opacity: CGFloat = 1
        var content: CGFloat = 0
        var outgoing: CGFloat = 0
        var slide: CGFloat = 0
        var shadowOpacity: CGFloat = 0
        var usesTargetShadow = true
    }

    let layout: NotchLayout
    let start: State
    let target: State
    let bounds: CGRect
    let moving: Bool
    var clock: NotchMotionClock
    private let spring: Spring
    private let replacingShadow: Bool

    init(
        from current: State, to layout: NotchLayout, prior: NotchGeometry.Body,
        replacingShadow: Bool
    ) {
        self.layout = layout
        self.replacingShadow = replacingShadow
        let closing = layout.mode == .collapsed
        let size = layout.frame.size
        let shape = NotchShapeState(layout.mode, flat: layout.geometry.neck == nil)
        target = State(size: size, shape: shape, opacity: layout.hidden ? 0 : 1,
                       content: closing ? 0 : 1, slide: closing && !layout.reduced ? 4 : 0,
                       shadowOpacity: closing ? 0 : 1)
        var origin = current
        if layout.reduced {
            origin = State(size: size, shape: shape, opacity: current.opacity,
                           content: current.content, outgoing: current.outgoing,
                           shadowOpacity: current.shadowOpacity)
        } else if !closing, current.content == 0 {
            origin.slide = 6
        }
        origin.usesTargetShadow = !replacingShadow
        start = origin
        let spring = layout.mode.spring(from: prior)
        self.spring = spring
        let pixel = 0.5 / layout.geometry.scale
        func settle(_ delta: CGFloat, _ velocity: CGFloat, epsilon: CGFloat) -> TimeInterval {
            spring.settlingDuration(target: delta, initialVelocity: velocity, epsilon: epsilon)
        }
        let width = size.width - origin.size.width
        let height = size.height - origin.size.height
        let settling = max(
            settle(width, origin.velocity.width, epsilon: pixel),
            settle(height, origin.velocity.height, epsilon: pixel),
            settle(shape.ear - origin.shape.ear, origin.earVelocity, epsilon: pixel),
            settle(shape.bottomRadius - origin.shape.bottomRadius, origin.bottomVelocity,
                   epsilon: pixel),
            settle(shape.topRadius - origin.shape.topRadius, origin.topVelocity, epsilon: pixel)
        )
        moving = settling > 0
        let duration = layout.reduced ? 0.1 : max(settling, settle(1, 0, epsilon: 0.004))
        clock = NotchMotionClock(duration: duration)
        let reach = CGSize(
            width: Self.excursion(spring, distance: width, velocity: origin.velocity.width,
                                  until: duration),
            height: Self.excursion(spring, distance: height, velocity: origin.velocity.height,
                                   until: duration)
        )
        bounds = layout.geometry.frame(size: CGSize(
            width: max(size.width, origin.size.width, origin.size.width + reach.width),
            height: max(size.height, origin.size.height, origin.size.height + reach.height)
        ))
    }

    private static func excursion(
        _ spring: Spring, distance: CGFloat, velocity: CGFloat, until end: TimeInterval
    ) -> CGFloat {
        var extreme: CGFloat = 0
        var time: TimeInterval = 0
        var moving = velocity != 0
        while moving, time < end {
            time += 0.001
            let value = spring.value(target: distance, initialVelocity: velocity, time: time)
            extreme = velocity > 0 ? max(extreme, value) : min(extreme, value)
            let now = spring.velocity(target: distance, initialVelocity: velocity, time: time)
            moving = now * velocity > 0
        }
        return extreme
    }

    func sample(at time: TimeInterval) -> State? {
        guard let elapsed = clock.elapsed(at: time) else { return nil }
        var state = start
        func component(
            _ from: CGFloat, _ destination: CGFloat, _ velocity: CGFloat
        ) -> (CGFloat, CGFloat) {
            let delta = destination - from
            let value = spring.value(target: delta, initialVelocity: velocity, time: elapsed)
            let speed = spring.velocity(target: delta, initialVelocity: velocity, time: elapsed)
            return (from + value, speed)
        }
        if moving {
            (state.size.width, state.velocity.width) = component(
                start.size.width, target.size.width, start.velocity.width
            )
            (state.size.height, state.velocity.height) = component(
                start.size.height, target.size.height, start.velocity.height
            )
            (state.shape.ear, state.earVelocity) = component(
                start.shape.ear, target.shape.ear, start.earVelocity
            )
            (state.shape.bottomRadius, state.bottomVelocity) = component(
                start.shape.bottomRadius, target.shape.bottomRadius, start.bottomVelocity
            )
            (state.shape.topRadius, state.topVelocity) = component(
                start.shape.topRadius, target.shape.topRadius, start.topVelocity
            )
        }
        let progress = layout.reduced ? elapsed / clock.duration :
            min(1, max(0, spring.value(target: 1.0, time: elapsed)))
        state.content += (target.content - start.content) * progress
        state.outgoing += (target.outgoing - start.outgoing) * progress
        state.opacity += (target.opacity - start.opacity) * progress
        state.slide += (target.slide - start.slide) * progress
        if replacingShadow {
            state.usesTargetShadow = progress >= 0.5
            let reveal = max(0, 2 * progress - 1)
            state.shadowOpacity = start.shadowOpacity * max(0, 1 - 2 * progress)
                + (layout.reduced ? reveal : reveal * reveal)
        } else {
            let reveal = layout.reduced ? progress : pow(progress, 4)
            let blend = target.shadowOpacity == 0 ? progress : reveal
            state.shadowOpacity += (target.shadowOpacity - start.shadowOpacity) * blend
        }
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
        driver = link
        link.add(to: .main, forMode: .common)
    }

    func stopLink() {
        driver?.invalidate()
        driver = nil
        motion = nil
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard link === driver else { return }
        motion?.clock.start(at: link.timestamp)
        guard let motion else { return }
        if let state = motion.sample(at: link.targetTimestamp) {
            draw(state, transition: motion)
        } else {
            stopLink()
            settle(motion)
        }
    }
}
