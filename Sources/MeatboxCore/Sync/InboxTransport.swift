import Foundation

public enum InboxError: Error, Equatable, LocalizedError {
    case wrongAccount
    case cursorExpired
    case invalidCursor
    case serverUpdateRequired
    case conflict(String, UInt32, TerminalOutcome?)
    case rejected(Int, String)
    case invalidAction(String)
    case preflight([ValidationIssue])
    case invalidMedia

    public var errorDescription: String? {
        switch self {
        case .wrongAccount: "This belongs to a different account."
        case .cursorExpired, .invalidCursor: "The inbox is out of date. Refresh and try again."
        case .serverUpdateRequired: SyncFailure.serverUpdateRequired.recovery
        case .conflict: "This request changed. Refresh and review it."
        case .rejected(401, _): SyncFailure.unauthorized.recovery
        case .rejected: "The server didn’t accept this. Refresh and try again."
        case let .invalidAction(reason): reason
        case let .preflight(issues): issues.map(\.message).joined(separator: " ")
        case .invalidMedia: "This file can’t be verified."
        }
    }
}

public struct AccountSession: Decodable, Sendable {
    public let migrationSeq: UInt64?
    public let accountId: AccountId
    public let accountDisplayName: String
    public let publicUrl: URL
    public let publicKeyEd25519: String
    public let credentialId: String
    public let credentialKind: String
    public let label: String
    public let allowAllProjects: Bool
    public let allowedProjectIds: [ProjectId]
    public let allowedOperations: [String]
    public let configVersion: UInt64
    public let serverTime: Timestamp
}

public struct InboxConfig: Decodable, Sendable {
    public let accountId: AccountId
    public let accountDisplayName: String
    public let publicUrl: URL
    public let publicKeyEd25519: String
    public let configVersion: UInt64
    public let projects: [JSONValue]
    public let aliases: [JSONValue]
    public let bindings: [JSONValue]
    public let showRealAfterPreviews: Bool
}

public enum PairingCode: Equatable, Sendable {
    case token(String)
    case shortCode(String)

    var fields: [String: String] {
        switch self {
        case let .token(value): ["token": value]
        case let .shortCode(value): ["shortCode": value]
        }
    }
}

public struct PairingOffer: Decodable, Sendable {
    public let manages: Bool
    public let offerId: String
    public let accountId: AccountId
    public let accountDisplayName: String
    public let publicUrl: URL
    public let publicKeyEd25519: String
    public let credentialKind: String
    public let label: String
    public let allowedProjects: [JSONValue]
    public let allowedOperations: [String]
    public let expiresAt: Timestamp
}

public struct PairedAccount: Decodable, Sendable {
    public let manages: Bool
    public let accountId: AccountId
    public let accountDisplayName: String
    public let credentialId: String
    public let credentialKind: String
    public let token: String
    public let publicKeyEd25519: String
    public let publicUrl: URL
    public let configVersion: UInt64
    public let config: InboxConfig
}

public struct DeliveryUpdate: Codable, Sendable {
    public let eventId: EventId
    public let delivery: DeliveryState
}

public struct SyncSnapshot: Codable, Sendable {
    public let cursor: UInt64
    public let configVersion: UInt64
    public let projects: [JSONValue]
    public let requests: [VersionedDecisionRequest]
    public let deliveryStates: [DeliveryUpdate]
    public let drafts: [RemoteDraft]
}

public struct SyncChange: Codable, Sendable {
    public let seq: UInt64
    public let request: VersionedDecisionRequest?
    public let deliveryState: DeliveryUpdate?
    public let draft: RemoteDraft?
}

public struct SyncPage: Codable, Sendable {
    public let cursor: UInt64
    public let hasMore: Bool
    public let configVersion: UInt64
    public let changes: [SyncChange]
}

public struct SubmissionReceipt: Codable, Sendable {
    public let status: String?
    public let replay: Bool?
    public let outcome: TerminalOutcome?
    public let event: EventEnvelope
    public let currentRevision: UInt32
}

public protocol InboxTransport: Sendable {
    var accountId: AccountId? { get }
    func ensureConversation(for requestId: RequestId) async throws -> URL
    func snapshot() async throws -> SyncSnapshot
    func changes(cursor: UInt64) async throws -> SyncPage
    func config(etag: String?) async throws -> (config: InboxConfig, etag: String)?
    func submit(_ pending: PendingSubmission) async throws -> SubmissionReceipt
    var tokenHash: String? { get }
}

public extension InboxTransport {
    func ensureConversation(for _: RequestId) async throws -> URL {
        throw InboxError.invalidAction("Conversation launch is unavailable.")
    }

    var tokenHash: String? {
        nil
    }
}

struct FailureBody: Decodable {
    let code: String
    let currentRevision: UInt32?
    let winningOutcome: TerminalOutcome?
    let issues: [Issue]?

    struct Issue: Decodable {
        let code: String
    }
}

public struct PendingSubmission: Codable, Equatable, Sendable {
    public enum Operation: Codable, Equatable, Sendable {
        case answer(AnswerSubmission)
        case correct(AnswerCorrection)
        case askBack(ClarificationQuestion, [AttachmentId], IdempotencyKey)
        case stopWaiting(RequestId, UInt32, IdempotencyKey)
    }

    public let operation: Operation
    public private(set) var goBackTo: UInt32?

    public var requestId: RequestId {
        switch operation {
        case let .answer(answer): answer.requestId
        case let .correct(correction): correction.submission.requestId
        case let .askBack(question, _, _): question.requestId
        case let .stopWaiting(id, _, _): id
        }
    }

    public var key: IdempotencyKey {
        switch operation {
        case let .answer(answer): answer.idempotencyKey
        case let .correct(correction): correction.submission.idempotencyKey
        case let .askBack(_, _, key), let .stopWaiting(_, _, key): key
        }
    }

    var route: String {
        switch operation {
        case .answer: "answer"
        case .correct: "correct"
        case .askBack, .stopWaiting: "clarifications"
        }
    }

    func body() throws -> Data {
        let encoder = JSONEncoder()
        switch operation {
        case let .answer(answer): return try encoder.encode(answer)
        case let .correct(correction): return try encoder.encode(correction)
        case let .askBack(question, anchors, _):
            guard case var .object(fields) = try JSONValue(encoding: question)
            else { throw ContractError.invalid("question") }
            if !anchors.isEmpty {
                fields["anchors"] = try JSONValue(encoding: anchors)
            }
            if let goBackTo {
                fields["goBackTo"] = .number(Decimal(goBackTo))
            }
            return try encoder.encode(fields)
        case let .stopWaiting(id, revision, _):
            return try encoder.encode([
                "requestId": .string(id.stringValue), "baseRevision": .number(Decimal(revision)),
                "stopWaiting": .bool(true),
            ] as [String: JSONValue])
        }
    }
}

extension PendingSubmission {
    var answer: AnswerPayload? {
        switch operation {
        case let .answer(value): value.answer
        case let .correct(value): value.submission.answer
        case .askBack, .stopWaiting: nil
        }
    }

    var screenshots: [ContentDigest] {
        guard case let .buildCheck(check)? = answer else { return [] }
        return check.checks.flatMap(\.attachmentIds).compactMap {
            try? ContentDigest($0.stringValue)
        }
    }

    var isPermission: Bool {
        if case .permission = answer {
            return true
        }
        return false
    }
}
