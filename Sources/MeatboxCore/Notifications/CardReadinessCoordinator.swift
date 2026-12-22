import Foundation

public struct CardReadinessProbes: Sendable {
    public typealias Probe = @MainActor @Sendable (RequestId, InboxStore) async -> Void
    let prepareSummary: Probe
    let prepareThumbnail: Probe

    public init(
        prepareSummary: @escaping Probe,
        prepareThumbnail: @escaping @MainActor @Sendable (RequestId, InboxStore) async throws
            -> Void
    ) {
        self.prepareSummary = prepareSummary
        self.prepareThumbnail = { id, store in
            while !Task.isCancelled {
                do {
                    return try await prepareThumbnail(id, store)
                } catch {
                    try? await Task.sleep(for: .seconds(1))
                }
            }
        }
    }
}

public enum CardReadinessResult: Sendable {
    case ready, timedOut, notEligible
}

@MainActor
public final class CardReadinessCoordinator {
    private let probes: CardReadinessProbes
    private let deadline: Duration

    public init(
        probes: CardReadinessProbes = .init(prepareSummary: { _, _ in },
                                            prepareThumbnail: { _, _ in }),
        deadline: Duration = .seconds(8)
    ) {
        self.probes = probes
        self.deadline = deadline
    }

    public func waitUntilReady(
        for event: NotificationEvent, in store: InboxStore, activeAccountId: AccountId?
    ) async -> CardReadinessResult {
        guard !Task.isCancelled, store.freshness == .live,
              store.cache.coveredRequest(for: event, accountId: activeAccountId) != nil
        else { return .notEligible }
        let wait = Wait()
        let limit = ContinuousClock.now.advanced(by: deadline)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                wait.continuation = continuation
                wait.tasks = [probes.prepareSummary, probes.prepareThumbnail].map { probe in
                    Task {
                        await probe(event.requestId, store)
                        wait.completed += 1
                        if wait.completed == 2 {
                            wait.finish(.ready)
                        }
                    }
                }
                wait.tasks.append(Task {
                    do { try await Task.sleep(until: limit) } catch { return }
                    wait.finish(.timedOut)
                })
            }
        } onCancel: {
            Task { @MainActor in wait.finish(.notEligible) }
        }
    }

    @MainActor
    private final class Wait {
        var tasks: [Task<Void, Never>] = []
        var completed = 0
        var continuation: CheckedContinuation<CardReadinessResult, Never>?

        func finish(_ result: CardReadinessResult) {
            guard let continuation else { return }
            self.continuation = nil
            for task in tasks {
                task.cancel()
            }
            tasks.removeAll()
            continuation.resume(returning: result)
        }
    }
}
