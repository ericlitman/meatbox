import Foundation
import MeatboxCore

actor FixtureInbox: InboxTransport {
    private struct Entry: Decodable {
        let request: VersionedDecisionRequest
        let draft: RemoteDraft?
    }

    private let drafts: [RemoteDraft]
    let accountId: AccountId?
    let unsupported: [UnsupportedEnvelope]
    private let requests: [DecisionRequest]
    private let source: URL
    private var cursor: UInt64 = 0
    private var pendingChanges: [SyncChange] = []

    init(path: String) throws {
        source = URL(filePath: path)
        let entries = try JSONDecoder().decode([Entry].self, from: Data(contentsOf: source))
        drafts = entries.compactMap(\.draft)
        requests = entries.compactMap {
            if case let .supported(value) = $0.request {
                return value
            }
            return nil
        }
        unsupported = entries.compactMap {
            if case let .unsupported(value) = $0.request {
                return value
            }
            return nil
        }
        accountId = try requests.first?.authority.recipientId ?? AccountId(UUID().uuidString)
    }

    @MainActor func store(root: URL? = nil) throws -> InboxStore {
        guard let accountId else { throw InboxError.wrongAccount }
        let directory = root ?? URL.cachesDirectory.appending(path: "preview")
            .appending(component: source.lastPathComponent)
        let account = AccountDirectory(root: directory, accountId: accountId)
        return try InboxStore(engine: SyncEngine(account: account, transport: self),
                              persistSummaries: false)
    }

    func snapshot() throws -> SyncSnapshot {
        try decodeFields([
            "cursor": .number(0), "configVersion": .number(1), "projects": .array([]),
            "requests": JSONValue(encoding: requests), "deliveryStates": .array([]),
            "drafts": JSONValue(encoding: drafts),
        ])
    }

    func changes(cursor: UInt64) throws -> SyncPage {
        let updates = pendingChanges.filter { $0.seq > cursor }
        let next = max(cursor, self.cursor)
        return try decodeFields([
            "cursor": .number(Decimal(next)), "configVersion": .number(1),
            "hasMore": .bool(false), "changes": JSONValue(encoding: updates),
        ])
    }

    func config(etag _: String?) async throws -> (config: InboxConfig, etag: String)? {
        nil
    }

    func submit(_ pending: PendingSubmission) throws -> SubmissionReceipt {
        guard let request = requests.first(where: { $0.identity.requestId == pending.requestId })
        else { throw InboxError.invalidAction("This sample request is unavailable.") }
        let event = JSONValue.string(UUID().uuidString)
        let payload: EventPayload
        let outcome: TerminalOutcome?
        var superseded: EventId?
        if case let .askBack(question, _, _) = pending.operation {
            try record(.waitingForReply, asking: question, for: request)
            payload = .clarificationQuestion(question)
            outcome = nil
        } else if case .stopWaiting = pending.operation {
            let waiting = latest(request)
            guard let question = waiting.clarifications.last?.question
            else { throw InboxError.invalidAction("This sample request is unavailable.") }
            try record(.open, for: waiting)
            payload = .clarificationQuestion(question)
            outcome = nil
        } else {
            let submission: AnswerSubmission
            if case let .correct(value) = pending.operation {
                submission = value.submission
                superseded = value.supersedesEventId
            } else if case let .answer(value) = pending.operation {
                submission = value
            } else {
                throw InboxError.invalidAction("This sample request is unavailable.")
            }
            let record: AnswerRecord = try decodeFields([
                "eventId": event, "answeredAt": .string(Date().ISO8601Format()),
                "submission": JSONValue(encoding: submission),
            ])
            payload = .answer(record)
            outcome = .answered(record)
        }
        return try decodeFields([
            "outcome": JSONValue(encoding: outcome),
            "currentRevision": JSONValue(encoding: request.revision.revision),
            "event": .object([
                "eventId": event, "delivery": .string("acknowledged"),
                "ownerConsumerId": JSONValue(encoding: request.returnRoute.ownerConsumerId),
                "conversationId": JSONValue(encoding: request.identity.conversationId),
                "supersedesEventId": JSONValue(encoding: superseded),
                "payload": JSONValue(encoding: payload),
            ]),
        ])
    }

    private func latest(_ request: DecisionRequest) -> DecisionRequest {
        for change in pendingChanges.reversed() {
            guard case let .supported(changed)? = change.request else { continue }
            if changed.identity == request.identity {
                return changed
            }
        }
        return request
    }

    private func record(
        _ state: RequestState, asking question: ClarificationQuestion? = nil,
        for request: DecisionRequest
    ) throws {
        guard case var .object(fields) = try JSONValue(encoding: request),
              case var .object(revision) = fields["revision"]
        else { throw InboxError.invalidAction("This sample request is unavailable.") }
        let now = try Timestamp(Date().ISO8601Format())
        revision["state"] = .string(state.rawValue)
        revision["updatedAt"] = .string(max(now, request.revision.updatedAt).stringValue)
        fields["revision"] = .object(revision)
        if let question {
            var clarifications: [JSONValue] =
                if case let .array(existing) = fields["clarifications"] {
                    existing
                } else {
                    []
                }
            try clarifications.append(.object(["question": JSONValue(encoding: question)]))
            fields["clarifications"] = .array(clarifications)
        }
        cursor += 1
        let change: SyncChange = try decodeFields([
            "seq": .number(Decimal(cursor)),
            "request": .object(fields),
        ])
        pendingChanges.append(change)
    }
}

func decodeFields<T: Decodable>(_ fields: [String: JSONValue]) throws -> T {
    try JSONDecoder().decode(T.self, from: JSONEncoder().encode(fields))
}
