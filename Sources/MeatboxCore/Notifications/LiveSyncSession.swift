import Foundation

@MainActor
public final class LiveSyncSession {
    private let connectionId = UUID().uuidString
    private let store: InboxStore
    private let transport: any LiveSyncTransport
    private weak var notifications: NotificationController?
    private let refresh: @MainActor () async -> Bool
    private var task: Task<Void, Never>?

    public init(
        store: InboxStore, transport: any LiveSyncTransport,
        notifications: NotificationController?, refresh: @escaping @MainActor () async -> Bool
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

    @discardableResult
    public func stop() -> Task<Void, Never> {
        task?.cancel()
        task = nil
        notifications?.stopLiveAlerts()
        return Task { [transport, connectionId] in
            await transport.releaseLiveSync(connectionId: connectionId)
        }
    }

    private func run() async {
        await notifications?.loadPermission()
        var seen: UInt64?
        var delay = Duration.seconds(1)
        while !Task.isCancelled {
            do {
                guard await refresh(), let cursor = store.cache.cursor else {
                    throw URLError(.cannotLoadFromNetwork)
                }
                try Task.checkCancellation()
                if seen == nil {
                    seen = cursor
                }
                guard let publications = try await transport.waitForPublications(
                    connectionId: connectionId, cursor: cursor, seenSeq: seen ?? cursor,
                    configVersion: store.cache.configVersion, waitSeconds: 25
                ) else { return await fallback() }
                try Task.checkCancellation()
                let received = ContinuousClock.now
                for publication in publications {
                    seen = publication.event.eventSeq
                    if publication.owner == .app {
                        notifications?.receiveLive(publication, at: received, transport: transport)
                    }
                }
                delay = .seconds(1)
            } catch {
                do { try await Task.sleep(for: delay) } catch { return }
                delay = min(delay * 2, .seconds(30))
            }
        }
    }

    private func fallback() async {
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            _ = await refresh()
        }
    }
}
