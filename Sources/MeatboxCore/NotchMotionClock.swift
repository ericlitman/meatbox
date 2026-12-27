import Foundation

public struct NotchMotionClock: Equatable, Sendable {
    public let duration: TimeInterval
    public private(set) var began: TimeInterval?

    public init(duration: TimeInterval) {
        self.duration = duration
    }

    public mutating func start(at time: TimeInterval) {
        began = began ?? time
    }

    public func elapsed(at time: TimeInterval) -> TimeInterval? {
        guard duration > 0 else { return nil }
        guard let began else { return 0 }
        let elapsed = max(0, time - began)
        return elapsed < duration ? elapsed : nil
    }
}
