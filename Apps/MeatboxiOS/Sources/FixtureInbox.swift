import Foundation
import MeatboxCore

struct FixtureInbox: InboxTransport {
    private struct Entry: Decodable {
        let request: VersionedDecisionRequest
        let draft: RemoteDraft?
    }

    private let drafts: [RemoteDraft]
    let accountId: AccountId?
    let unsupported: [UnsupportedEnvelope]
    private let requests: [DecisionRequest]
    private let source: URL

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

    @MainActor func store() throws -> InboxStore {
        guard let accountId else { throw InboxError.wrongAccount }
        let root = URL.cachesDirectory.appending(path: "preview")
            .appending(component: source.lastPathComponent)
        let account = AccountDirectory(root: root, accountId: accountId)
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
        try decodeFields([
            "cursor": .number(Decimal(cursor)), "configVersion": .number(1),
            "hasMore": .bool(false), "changes": .array([]),
        ])
    }

    func config(etag _: String?) async throws -> (config: InboxConfig, etag: String)? {
        nil
    }

    func submit(_ pending: PendingSubmission) throws -> SubmissionReceipt {
        guard let request = requests.first(where: { $0.identity.requestId == pending.requestId })
        else { throw InboxError.invalidAction("fixture") }
        let event = JSONValue.string(UUID().uuidString)
        let payload: EventPayload
        let outcome: TerminalOutcome?
        if case let .askBack(question, _, _) = pending.operation {
            payload = .clarificationQuestion(question)
            outcome = nil
        } else {
            let submission: AnswerSubmission
            if case let .correct(value) = pending.operation {
                submission = value.submission
            } else if case let .answer(value) = pending.operation {
                submission = value
            } else {
                throw InboxError.invalidAction("fixture")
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
                "payload": JSONValue(encoding: payload),
            ]),
        ])
    }
}
