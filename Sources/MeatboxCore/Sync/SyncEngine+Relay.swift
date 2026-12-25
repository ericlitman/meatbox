import Foundation

struct RelayedResult {
    let pending: PendingSubmission
    let rejection: String?
}

extension SyncEngine {
    public nonisolated var relaysAnswers: Bool {
        relay != nil
    }

    nonisolated var relay: (any RelayTransport)? {
        transport as? any RelayTransport
    }

    func awaitsMac(_ pending: PendingSubmission) -> Bool {
        cache.relayed.contains(pending.key) && (relay != nil || pending.isPermission)
    }

    func relayReplies() async throws -> [RelayedResult] {
        guard let relay else { return [] }
        var results: [RelayedResult] = []
        for pending in cache.journal where awaitsMac(pending) {
            switch try await relay.reply(for: pending.key) {
            case .absent where pending.isPermission:
                results.append(RelayedResult(pending: pending, rejection: "confirmation_required"))
            case .absent: try await relay.send(pending)
            case .waiting: break
            case .accepted: results.append(RelayedResult(pending: pending, rejection: nil))
            case let .rejected(code):
                results.append(RelayedResult(pending: pending, rejection: code))
            }
        }
        return results
    }

    func settleRelayed(_ results: [RelayedResult]) async throws {
        for result in results {
            try commit { $0.settle(result.pending, code: result.rejection) }
        }
        if relay == nil {
            for pending in cache.journal where awaitsMac(pending) && !cache.canGrant(pending) {
                try commit { $0.settle(pending, code: nil) }
            }
        }
        try? settleAskBacks()
        guard let forgetRelayed else { return }
        for key in cache.relayed where !cache.journal.contains(where: { $0.key == key }) {
            guard await (try? forgetRelayed(key)) != nil else { continue }
            try commit { $0.forgetRelayed(key) }
        }
    }
}

private extension InboxCache {
    func canGrant(_ pending: PendingSubmission) -> Bool {
        guard case let .answer(answer) = pending.operation,
              let revision = requests[pending.requestId]?.revision else { return false }
        return revision.state == .open && revision.revision == answer.baseRevision &&
            (revision.expiresAt?.date ?? .distantFuture) > Date()
    }
}

extension PendingSubmission {
    var isStop: Bool {
        if case .stopWaiting = operation {
            return true
        }
        return false
    }

    var hasFiles: Bool {
        answer?.replyAttachments.isEmpty == false || !screenshots.isEmpty
    }
}
