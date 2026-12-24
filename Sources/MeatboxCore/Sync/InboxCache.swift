import Foundation

struct AskBackSettlement: Codable, Equatable, Sendable {
    let question: ClarificationQuestion
    let anchors: [AttachmentId]
}

private struct ClearedHistoryState: Codable, Sendable {
    var hidden: Set<SettledReceiptIdentity>
    var lastCleared: [SettledReceiptIdentity]
}

public struct InboxCache: Codable, Sendable {
    public private(set) var cursor: UInt64?
    public private(set) var configVersion: UInt64?
    public private(set) var projects: [JSONValue] = []
    public private(set) var requests: [RequestId: DecisionRequest] = [:]
    public private(set) var unsupported: [String: UnsupportedEnvelope] = [:]
    public private(set) var deliveries: [EventId: DeliveryState] = [:]
    public internal(set) var journal: [PendingSubmission] = []
    public internal(set) var conflicts: [RequestId: String] = [:]
    public internal(set) var muted: Set<ProjectId> = []
    public internal(set) var snoozed: [RequestId: Date] = [:]
    public private(set) var tokenHash: String?
    private var askBackSettlements: [AskBackSettlement]?
    private var relayedKeys: Set<IdempotencyKey>?

    private var clearedHistory: ClearedHistoryState?

    public var hiddenAnswered: Set<SettledReceiptIdentity> {
        clearedHistory?.hidden ?? []
    }

    public var lastClearedAnswered: [SettledReceiptIdentity] {
        clearedHistory?.lastCleared ?? []
    }

    public var canUndoClearRecentHistory: Bool {
        !lastClearedAnswered.isEmpty
    }

    mutating func clearRecentHistory(_ identities: [SettledReceiptIdentity], now: Date) {
        let recent = recentSettledIdentities(now: now)
        var hidden = hiddenAnswered
        let added = identities.filter { recent.contains($0) && hidden.insert($0).inserted }
        if !added.isEmpty {
            clearedHistory = ClearedHistoryState(hidden: hidden, lastCleared: added)
        }
    }

    mutating func undoClearRecentHistory() {
        let restored = lastClearedAnswered
        clearedHistory?.hidden.subtract(restored)
        clearedHistory?.lastCleared = []
    }

    mutating func pruneHistory(now: Date) {
        guard cursor != nil, var history = clearedHistory else { return }
        history.hidden.formIntersection(recentSettledIdentities(now: now))
        history.lastCleared = history.lastCleared.filter(history.hidden.contains)
        clearedHistory = history.hidden.isEmpty ? nil : history
    }

    private func recentSettledIdentities(now: Date) -> Set<SettledReceiptIdentity> {
        var settled = self
        settled.journal = []
        let answered = InboxOrdering.project(settled, freshness: .live, now: now)[.answered]
        return Set(answered.filter { $0.historyDeadline > now }.compactMap(\.settledIdentity))
    }

    var pendingAskBackSettlements: [AskBackSettlement] {
        get { askBackSettlements ?? [] }
        set { askBackSettlements = newValue.isEmpty ? nil : newValue }
    }

    public var relayed: Set<IdempotencyKey> {
        relayedKeys ?? []
    }

    mutating func markRelayed(_ key: IdempotencyKey) {
        relayedKeys = relayed.union([key])
    }

    mutating func forgetRelayed(_ key: IdempotencyKey) {
        relayedKeys?.remove(key)
    }

    mutating func settle(_ pending: PendingSubmission, code: String?) {
        journal.removeAll { $0.key == pending.key }
        conflicts[pending.requestId] = code
        if code == nil, case let .askBack(question, anchors, _) = pending.operation {
            pendingAskBackSettlements.append(
                AskBackSettlement(question: question, anchors: anchors)
            )
        }
    }

    mutating func refetch() {
        cursor = nil
    }

    var snapshot: SyncSnapshot? {
        guard let cursor, let configVersion else { return nil }
        return SyncSnapshot(
            cursor: cursor, configVersion: configVersion, projects: projects,
            requests: requests.values.map { .supported($0) }
                + unsupported.values.map { .unsupported($0) },
            deliveryStates: deliveries.map { DeliveryUpdate(eventId: $0, delivery: $1) },
            drafts: []
        )
    }

    mutating func reset(_ snapshot: SyncSnapshot, account: AccountId) throws {
        cursor = snapshot.cursor
        configVersion = snapshot.configVersion
        projects = snapshot.projects
        requests.removeAll()
        unsupported.removeAll()
        deliveries.removeAll()
        for request in snapshot.requests {
            try upsert(request, account: account)
        }
        for delivery in snapshot.deliveryStates {
            update(delivery)
        }
    }

    mutating func apply(
        _ page: SyncPage,
        config: InboxConfig?,
        account: AccountId
    ) throws -> [RemoteDraft] {
        guard let previous = cursor, page.cursor >= previous,
              !page.hasMore || page.cursor > previous else { throw InboxError.invalidCursor }
        var drafts: [RemoteDraft] = []
        var latest = previous
        for change in page.changes.sorted(by: { $0.seq < $1.seq }) where change.seq > latest {
            guard change.seq <= page.cursor,
                  change.request != nil || change.deliveryState != nil || change.draft != nil
            else { throw InboxError.invalidCursor }
            if let request = change.request {
                try upsert(request, account: account)
            }
            if let delivery = change.deliveryState {
                update(delivery)
            }
            if let draft = change.draft {
                drafts.append(draft)
            }
            latest = change.seq
        }
        cursor = page.cursor
        if let config {
            guard config.accountId == account else { throw InboxError.wrongAccount }
            configVersion = config.configVersion
            projects = config.projects
        }
        return drafts
    }

    private mutating func upsert(_ versioned: VersionedDecisionRequest, account: AccountId) throws {
        let request: DecisionRequest
        switch versioned {
        case let .supported(value): request = value
        case let .unsupported(envelope):
            if let id = envelope.requestId {
                unsupported[id] = envelope
                requests = requests.filter { $0.key.stringValue != id }
            }
            return
        }
        guard request.authority.recipientId == account else { throw InboxError.wrongAccount }
        let id = request.identity.requestId
        if let old = requests[id] {
            let next = request.revision
            guard next.revision >= old.revision.revision,
                  next.updatedAt >= old.revision.updatedAt,
                  !old.revision.state.isTerminal || next.state.isTerminal else { return }
            guard next.receivedAt == old.revision.receivedAt else {
                throw ContractError.invalid("receivedAt")
            }
        }
        requests[id] = request
        unsupported[id.stringValue] = nil
    }

    mutating func adoptServerState(of server: Self) {
        cursor = server.cursor
        configVersion = server.configVersion
        projects = server.projects
        requests = server.requests
        unsupported = server.unsupported
        deliveries = server.deliveries
    }

    mutating func rescope(to tokenHash: String) {
        adoptServerState(of: Self())
        self.tokenHash = tokenHash
    }

    private mutating func update(_ change: DeliveryUpdate) {
        let order: [DeliveryState] = [.saved, .transportAccepted, .acknowledged, .retired]
        let old = deliveries[change.eventId]
        if order.prefix(while: { $0 != old }).contains(change.delivery), old != nil {
            return
        }
        deliveries[change.eventId] = change.delivery
    }

    mutating func accept(_ receipt: SubmissionReceipt, for pending: PendingSubmission) throws {
        let id = pending.requestId
        guard let request = requests[id],
              request.identity.conversationId == receipt.event.conversationId,
              receipt.currentRevision == request.revision.revision
        else {
            throw ContractError.invalid("receipt")
        }
        switch (receipt.outcome, pending.operation) {
        case let (.answered(record), _):
            guard record.eventId == receipt.event.eventId, record.submission.requestId == id,
                  record.submission.idempotencyKey == pending.key
            else {
                throw ContractError.invalid("answer receipt")
            }
            requests[id] = request.updating(.answered, outcome: receipt.outcome,
                                            updatedAt: record.answeredAt)
        case let (nil, .askBack(question, _, _)):
            guard case .clarificationQuestion(question) = receipt.event.payload else {
                throw ContractError.invalid("clarification receipt")
            }
            requests[id] = request.updating(.waitingForReply, question: question)
        default: throw ContractError.invalid("submission receipt")
        }
        update(DeliveryUpdate(eventId: receipt.event.eventId, delivery: receipt.event.delivery))
        journal.removeAll { $0.key == pending.key }
        conflicts[id] = nil
    }

    mutating func reject(_ pending: PendingSubmission, code: String, winner: TerminalOutcome?) {
        let id = pending.requestId
        journal.removeAll { $0.key == pending.key }
        conflicts[id] = code
        if case let .answered(record) = winner, record.submission.requestId == id {
            requests[id] = requests[id]?.updating(.answered, outcome: winner,
                                                  updatedAt: record.answeredAt)
        } else if code == "expired" {
            requests[id] = requests[id]?.updating(.expired, outcome: .expired)
        } else if code != "unsupported_schema" {
            cursor = nil
        }
    }
}

extension DecisionRequest {
    func updating(
        _ state: RequestState,
        outcome: TerminalOutcome? = nil,
        updatedAt: Timestamp? = nil,
        question: ClarificationQuestion? = nil
    ) -> Self {
        let next = Revision(revision: revision.revision, state: state,
                            receivedAt: revision.receivedAt,
                            updatedAt: updatedAt ?? revision.updatedAt,
                            expiresAt: revision.expiresAt, contentDigest: revision.contentDigest,
                            changeSummary: revision.changeSummary,
                            invalidatedIds: revision.invalidatedIds)
        var messages = clarifications
        if let question {
            messages.append(Clarification(question: question, reply: nil))
        }
        return Self(schemaVersion: schemaVersion, requiredFeatures: requiredFeatures,
                    identity: identity, revision: next, presentation: presentation,
                    evidence: evidence, authority: authority, returnRoute: returnRoute,
                    interaction: interaction, clarifications: messages, outcome: outcome)
    }
}
