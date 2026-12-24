public struct NotchHover: Equatable, Sendable {
    public enum Effect: Equatable, Sendable {
        case none, wait(Duration), cancel, expand(UInt32), raise, dismiss
    }

    private enum Phase: Equatable, Sendable {
        case idle, dwelling(UInt32), open(UInt32), leaving(UInt32)
    }

    private static let dwell = Duration.milliseconds(220)
    private static let exit = Duration.milliseconds(180)
    private var phase = Phase.idle
    private var lastZone: UInt32?

    public init() {}

    public var isOpen: Bool {
        switch phase {
        case .open, .leaving: true
        case .idle, .dwelling: false
        }
    }

    public func isDwelling(in zone: UInt32?) -> Bool {
        guard case let .dwelling(display) = phase else { return false }
        return display == zone
    }

    public mutating func pointer(zone: UInt32?, overBody: Bool, ready: Bool) -> Effect {
        defer { lastZone = zone }
        switch phase {
        case .idle:
            guard ready, let zone, zone != lastZone else { return .none }
            phase = .dwelling(zone)
            return .wait(Self.dwell)
        case let .dwelling(display):
            guard ready, let zone else {
                phase = .idle
                return .cancel
            }
            guard display != zone else { return .none }
            phase = .dwelling(zone)
            return .wait(Self.dwell)
        case let .open(display):
            guard !overBody, zone != display else { return .none }
            phase = .leaving(display)
            return .wait(Self.exit)
        case let .leaving(display):
            guard overBody || zone == display else { return .none }
            phase = .open(display)
            return .cancel
        }
    }

    public mutating func elapsed(detached: Bool) -> Effect {
        switch phase {
        case .dwelling where detached:
            phase = .idle
            return .raise
        case let .dwelling(display):
            phase = .open(display)
            return .expand(display)
        case .leaving:
            phase = .idle
            return .dismiss
        case .idle, .open:
            return .none
        }
    }

    public mutating func reset() {
        phase = .idle
    }
}
