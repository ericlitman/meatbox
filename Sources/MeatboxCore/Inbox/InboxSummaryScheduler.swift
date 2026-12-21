public struct InboxSummaryScheduler<
    StoreID: Equatable & Sendable,
    Input: Equatable & Sendable,
    Key: Hashable & Sendable
>: Sendable {
    public enum Action: Equatable, Sendable {
        case keep
        case cancel
        case start(UInt64)
    }

    private struct Target: Equatable, Sendable {
        let store: StoreID
        let inputs: [Input]
    }

    private struct Run: Equatable, Sendable {
        let token: UInt64
        let target: Target
    }

    public private(set) var results: [Key: String] = [:]
    public private(set) var holding = false
    private var pending: [Key: String] = [:]
    private var accepted: [Key: String] = [:]
    private var active: Run?
    private var settled: Target?
    private var nextToken: UInt64 = 0

    public init() {}

    public var hasPending: Bool {
        !pending.isEmpty
    }

    public func isActive(_ token: UInt64) -> Bool {
        active?.token == token
    }

    public func acceptedText(for key: Key) -> String? {
        accepted[key]
    }

    public func hasResult(for key: Key) -> Bool {
        results[key] != nil || pending[key] != nil
    }

    public mutating func schedule(_ inputs: [Input], in store: StoreID) -> Action {
        guard !inputs.isEmpty else {
            let hadActive = active != nil
            active = nil
            settled = nil
            return hadActive ? .cancel : .keep
        }
        let target = Target(store: store, inputs: inputs)
        if active?.target == target || (active == nil && settled == target) {
            return .keep
        }
        nextToken += 1
        let token = nextToken
        active = Run(token: token, target: target)
        settled = nil
        return .start(token)
    }

    @discardableResult
    public mutating func publish(
        _ display: String,
        accepted acceptedText: String?,
        for key: Key,
        token: UInt64
    ) -> Bool {
        guard active?.token == token else { return false }
        if let acceptedText {
            accepted[key] = acceptedText
        }
        if holding {
            pending[key] = display
        } else {
            results[key] = display
        }
        return true
    }

    public mutating func finish(token: UInt64, completed: Bool) {
        guard let run = active, run.token == token else { return }
        active = nil
        settled = completed ? run.target : nil
    }

    public mutating func setHolding(_ held: Bool) {
        holding = held
        if !held, !pending.isEmpty {
            results.merge(pending) { _, new in new }
            pending.removeAll()
        }
    }

    public mutating func clear() {
        active = nil
        settled = nil
        holding = false
        pending.removeAll()
        accepted.removeAll()
        results.removeAll()
    }
}
