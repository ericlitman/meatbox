public struct ListScrollHold: Equatable, Sendable {
    private enum Phase: Equatable, Sendable {
        case idle, gesture, wheel
    }

    private static let wheelPause = Duration.milliseconds(250)
    private var phase = Phase.idle

    public init() {}

    public var isScrolling: Bool {
        phase != .idle
    }

    public mutating func began() {
        phase = .gesture
    }

    public mutating func moved() -> Duration? {
        guard phase != .gesture else { return nil }
        phase = .wheel
        return Self.wheelPause
    }

    public mutating func ended() {
        phase = .idle
    }

    public mutating func settled() {
        guard phase == .wheel else { return }
        phase = .idle
    }

    public mutating func reset() {
        phase = .idle
    }
}
