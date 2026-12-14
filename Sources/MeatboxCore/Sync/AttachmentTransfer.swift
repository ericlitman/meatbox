import Foundation
import os

public final class PlaybackLease: Sendable {
    public let url: URL
    private let path: String

    init(_ url: URL) {
        let path = AccountDirectory.canonicalPath(url)
        self.url = url
        self.path = path
        AttachmentStore.leases.withLock { $0[path, default: 0] += 1 }
    }

    deinit {
        AttachmentStore.leases.withLock { [path] leases in
            leases[path] = leases[path].flatMap { $0 > 1 ? $0 - 1 : nil }
        }
    }
}

struct TransferKey: Hashable {
    let account: String
    let digest: ContentDigest
    let byteSize: UInt64
}

final class Transfer: Sendable {
    private struct State {
        var members: Set<UUID> = []
        var waiting: [UUID: CheckedContinuation<PlaybackLease, any Error>] = [:]
        var cancelled: Set<UUID> = []
        var observers: [UUID: @Sendable (Int64) -> Void] = [:]
        var result: Result<PlaybackLease, any Error>?
        var task: Task<Void, Never>?
        var abandoned = false
        var received: Int64 = 0
    }

    private static let registry = OSAllocatedUnfairLock(initialState: [TransferKey: Transfer]())
    let key: TransferKey
    private let state = OSAllocatedUnfairLock(initialState: State())

    private init(key: TransferKey) {
        self.key = key
    }

    static func join(
        _ key: TransferKey,
        waiter: UUID,
        progress: @escaping @Sendable (Int64) -> Void,
        work: @escaping @Sendable (Transfer) async throws -> PlaybackLease
    ) -> Transfer {
        let (transfer, received) = registry.withLock { entries in
            let previous = entries[key]
            if let previous, let received = previous.admit(waiter, progress) {
                return (previous, received)
            }
            let created = Transfer(key: key)
            _ = created.admit(waiter, progress)
            entries[key] = created
            created.start(after: previous?.state.withLock { $0.task }, work)
            return (created, Int64(0))
        }
        if received > 0 {
            progress(received)
        }
        return transfer
    }

    static func active(in account: AccountDirectory) -> [TransferKey] {
        registry.withLock { $0.keys.filter { $0.account == account.key } }
    }

    func wait(_ waiter: UUID) async throws -> PlaybackLease {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let outcome = state.withLock { current -> Result<PlaybackLease, any Error>? in
                    if current.cancelled.remove(waiter) != nil {
                        return .failure(CancellationError())
                    }
                    if let result = current.result {
                        return result
                    }
                    current.waiting[waiter] = continuation
                    return nil
                }
                if let outcome {
                    continuation.resume(with: outcome)
                }
            }
        } onCancel: {
            leave(waiter)
        }
    }

    func report(_ count: Int64) {
        let observers = state.withLock { current in
            current.received = count
            return Array(current.observers.values)
        }
        for observer in observers {
            observer(count)
        }
    }

    private func admit(
        _ waiter: UUID,
        _ progress: @escaping @Sendable (Int64) -> Void
    ) -> Int64? {
        state.withLock { current in
            guard !current.abandoned, current.result == nil else { return nil }
            current.members.insert(waiter)
            current.observers[waiter] = progress
            return current.received
        }
    }

    private func start(
        after previous: Task<Void, Never>?,
        _ work: @escaping @Sendable (Transfer) async throws -> PlaybackLease
    ) {
        let task = Task {
            await previous?.value
            let result: Result<PlaybackLease, any Error>
            do {
                result = try await .success(work(self))
            } catch {
                result = .failure(error)
            }
            finish(result)
        }
        state.withLock { $0.task = task }
    }

    private func leave(_ waiter: UUID) {
        let (continuation, task) = state.withLock { current in
            guard current.members.remove(waiter) != nil else {
                return (
                    CheckedContinuation<PlaybackLease, any Error>?.none,
                    Task<Void, Never>?.none
                )
            }
            current.observers[waiter] = nil
            let continuation = current.waiting.removeValue(forKey: waiter)
            if continuation == nil {
                current.cancelled.insert(waiter)
            }
            guard current.members.isEmpty, current.result == nil else { return (continuation, nil) }
            current.abandoned = true
            return (continuation, current.task)
        }
        continuation?.resume(throwing: CancellationError())
        task?.cancel()
    }

    private func finish(_ result: Result<PlaybackLease, any Error>) {
        let waiting = state.withLock { current in
            current.result = result
            current.members.removeAll()
            current.observers.removeAll()
            defer { current.waiting.removeAll() }
            return Array(current.waiting.values)
        }
        Self.registry.withLock { entries in
            if entries[key] === self {
                entries[key] = nil
            }
        }
        for continuation in waiting {
            continuation.resume(with: result)
        }
    }
}
