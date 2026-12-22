import Foundation

@MainActor
public final class LiveSyncSession {
    private struct PendingAck {
        let sessionId: String
        let ackSeq: UInt64
        let events: [NotificationEvent]
        let pushActive: Bool
    }

    private let store: InboxStore
    private let transport: any LiveSyncTransport
    private let notifications: @MainActor () -> NotificationController?
    private let refresh: @MainActor () async -> Bool
    private let waitSeconds = 25
    private let leaseSeconds = 40
    private let fallbackInterval: Duration = .seconds(15)
    private let initialBackoff: Duration = .seconds(1)
    private let maxBackoff: Duration = .seconds(30)
    private var task: Task<Void, Never>?
    private var lease: LiveSyncSessionState?
    private var pending: PendingAck?

    public init(
        store: InboxStore, transport: any LiveSyncTransport,
        notifications: @escaping @MainActor () -> NotificationController?,
        refresh: @escaping @MainActor () async -> Bool
    ) {
        self.store = store
        self.transport = transport
        self.notifications = notifications
        self.refresh = refresh
    }

    public func start() {
        guard task == nil else { return }
        task = Task { await run() }
    }

    public func stop(releaseLease: Bool) async {
        task?.cancel()
        task = nil
        let previous = lease?.sessionId
        lease = nil
        pending = nil
        if releaseLease, let previous {
            await transport.releaseLiveSync(sessionId: previous)
        }
    }

    private func run() async {
        var delay = initialBackoff
        var refreshed = await refresh()
        while !Task.isCancelled {
            do {
                guard refreshed, store.cache.cursor != nil else {
                    throw URLError(.cannotLoadFromNetwork)
                }
                let opening = lease == nil
                let result = try await advance()
                try Task.checkCancellation()
                guard case let .value(state) = result else { return await fallback() }
                lease = state.leaseActive ? state : nil
                if let ack = pending {
                    pending = nil
                    let granted = ack.events.filter {
                        !state.pushActive || $0.eventSeq <= state.grantedThroughSeq
                    }
                    await notifications()?.presentLiveEvents(granted, in: store)
                }
                if !opening {
                    delay = initialBackoff
                }
            } catch {
                guard !Task.isCancelled else { return }
                if let ack = pending, !ack.pushActive {
                    pending = nil
                    lease = nil
                    await notifications()?.presentLiveEvents(ack.events, in: store)
                }
                do { try await Task.sleep(for: delay) } catch { return }
                delay = min(delay * 2, maxBackoff)
                refreshed = await refresh()
            }
        }
    }

    private func advance() async throws -> LiveSyncOutcome<LiveSyncSessionState> {
        if let pending {
            return try await acknowledge(pending)
        }
        guard let lease, let cursor = store.cache.cursor else {
            return try await transport.openLiveSync(leaseSeconds: leaseSeconds)
        }
        let result = try await transport.pollLiveSync(
            sessionId: lease.sessionId, cursor: cursor, afterSeq: lease.ackedSeq,
            configVersion: store.cache.configVersion, waitSeconds: waitSeconds
        )
        guard case let .value(poll) = result else { return .unsupported }
        try Task.checkCancellation()
        guard poll.leaseActive else {
            self.lease = nil
            return try await transport.openLiveSync(leaseSeconds: leaseSeconds)
        }
        if poll.changed {
            guard await refresh() else { throw URLError(.cannotLoadFromNetwork) }
            try Task.checkCancellation()
            if !poll.publications.isEmpty {
                let events = await notifications()?.prepareLiveEvents(
                    poll.publications, in: store
                ) ?? []
                try Task.checkCancellation()
                guard let last = events.last else { throw URLError(.cannotLoadFromNetwork) }
                let ack = PendingAck(sessionId: lease.sessionId, ackSeq: last.eventSeq,
                                     events: events, pushActive: poll.pushActive)
                pending = ack
                return try await acknowledge(ack)
            }
        }
        return try await transport.updateLiveSync(
            sessionId: lease.sessionId, ackSeq: nil, leaseSeconds: leaseSeconds
        )
    }

    private func acknowledge(
        _ ack: PendingAck
    ) async throws -> LiveSyncOutcome<LiveSyncSessionState> {
        try await transport.updateLiveSync(
            sessionId: ack.sessionId, ackSeq: ack.ackSeq, leaseSeconds: leaseSeconds
        )
    }

    private func fallback() async {
        while !Task.isCancelled {
            do { try await Task.sleep(for: fallbackInterval) } catch { return }
            _ = await refresh()
        }
    }
}
