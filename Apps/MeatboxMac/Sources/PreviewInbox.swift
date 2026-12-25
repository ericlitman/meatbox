import Foundation
import MeatboxCore

extension JSONValue {
    func decoded<Value: Decodable>() throws -> Value {
        try JSONDecoder().decode(Value.self, from: JSONEncoder().encode(self))
    }
}

struct PreviewInbox: InboxTransport {
    private struct Fixture: Decodable {
        let request: VersionedDecisionRequest
        let draft: RemoteDraft?
    }

    private let drafts: [RemoteDraft]
    let accountId: AccountId?
    let requests: [DecisionRequest]
    let unsupported: [UnsupportedEnvelope]

    init(file: URL) throws {
        let fixtures = try JSONDecoder().decode([Fixture].self, from: Data(contentsOf: file))
        drafts = fixtures.compactMap(\.draft)
        requests = fixtures.compactMap {
            if case let .supported(value) = $0.request {
                return value
            }
            return nil
        }
        unsupported = fixtures.compactMap {
            if case let .unsupported(value) = $0.request {
                return value
            }
            return nil
        }
        accountId = requests.first?.authority.recipientId
    }

    func snapshot() async throws -> SyncSnapshot {
        try JSONValue.object([
            "cursor": .number(0), "configVersion": .number(1),
            "projects": .array([]), "requests": JSONValue(encoding: requests),
            "deliveryStates": .array([]), "drafts": JSONValue(encoding: drafts),
        ]).decoded()
    }

    func changes(cursor: UInt64) async throws -> SyncPage {
        try JSONValue.object([
            "cursor": .number(Decimal(cursor)), "configVersion": .number(1),
            "hasMore": .bool(false), "changes": .array([]),
        ]).decoded()
    }

    func config(etag _: String?) async throws -> (config: InboxConfig, etag: String)? {
        nil
    }

    func submit(_ pending: PendingSubmission) async throws -> SubmissionReceipt {
        guard let request = requests.first(where: { $0.identity.requestId == pending.requestId })
        else { throw InboxError.invalidAction("Missing preview request") }
        let event = JSONValue.string(UUID().uuidString)
        var receipt: [String: JSONValue] = [
            "currentRevision": .number(Decimal(request.revision.revision)),
        ]
        var envelope: [String: JSONValue] = try [
            "eventId": event, "delivery": .string("acknowledged"),
            "conversationId": JSONValue(encoding: request.identity.conversationId),
            "ownerConsumerId": JSONValue(encoding: request.returnRoute.ownerConsumerId),
        ]
        switch pending.operation {
        case let .askBack(question, _, _):
            guard case var .object(fields) = try JSONValue(encoding: question)
            else { throw ContractError.invalid("question") }
            fields["kind"] = .string("clarificationQuestion")
            envelope["payload"] = .object(fields)
        case let .stopWaiting(id, revision, _):
            envelope["payload"] = try .object([
                "kind": .string("clarificationQuestion"), "text": .string(""),
                "requestId": JSONValue(encoding: id), "baseRevision": .number(Decimal(revision)),
            ])
        case .answer, .correct:
            let submission: AnswerSubmission
            if case let .correct(value) = pending.operation {
                submission = value.submission
                envelope["supersedesEventId"] = try JSONValue(encoding: value.supersedesEventId)
            } else if case let .answer(value) = pending.operation {
                submission = value
            } else {
                throw ContractError.invalid("answer")
            }
            var fields: [String: JSONValue] = try [
                "kind": .string("answered"), "eventId": event,
                "answeredAt": .string(Date.now.ISO8601Format()),
                "submission": JSONValue(encoding: submission),
            ]
            receipt["outcome"] = .object(fields)
            fields["kind"] = .string("answer")
            envelope["payload"] = .object(fields)
        }
        receipt["event"] = .object(envelope)
        return try JSONValue.object(receipt).decoded()
    }
}
