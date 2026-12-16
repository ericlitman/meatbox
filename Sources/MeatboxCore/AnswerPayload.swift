import Foundation

public struct AnswerSubmission: Codable, Equatable, Sendable {
    public let requestId: RequestId
    public let baseRevision: UInt32
    public let idempotencyKey: IdempotencyKey
    public let answer: AnswerPayload
}

public enum AnswerPayload: Codable, Equatable, Sendable {
    case choice(ChoiceAnswer)
    case response(ResponseAnswer)
    case permission(PermissionAnswer)
    case subset(SubsetAnswer)
    case rank(RankAnswer)
    case rate(RateAnswer)
    case buildCheck(BuildAnswer)
    case unknown(UnknownAnswer)
    public init(from decoder: Decoder) throws {
        let tag = try WireTag(from: decoder)
        switch tag.kind {
        case "choice": self = try .choice(ChoiceAnswer(from: decoder))
        case "response": self = try .response(ResponseAnswer(from: decoder))
        case "permission": self = try .permission(PermissionAnswer(from: decoder))
        case "subset": self = try .subset(SubsetAnswer(from: decoder))
        case "rank": self = try .rank(RankAnswer(from: decoder))
        case "rate": self = try .rate(RateAnswer(from: decoder))
        case "buildCheck": self = try .buildCheck(BuildAnswer(from: decoder))
        default: self = try .unknown(UnknownAnswer(from: decoder))
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case let .choice(value):
            try WireTag(kind: "choice").encode(to: encoder)
            try value.encode(to: encoder)
        case let .response(value):
            try WireTag(kind: "response").encode(to: encoder)
            try value.encode(to: encoder)
        case let .permission(value):
            try WireTag(kind: "permission").encode(to: encoder)
            try value.encode(to: encoder)
        case let .subset(value):
            try WireTag(kind: "subset").encode(to: encoder)
            try value.encode(to: encoder)
        case let .rank(value):
            try WireTag(kind: "rank").encode(to: encoder)
            try value.encode(to: encoder)
        case let .rate(value):
            try WireTag(kind: "rate").encode(to: encoder)
            try value.encode(to: encoder)
        case let .buildCheck(value):
            try WireTag(kind: "buildCheck").encode(to: encoder)
            try value.encode(to: encoder)
        case let .unknown(value): try value.encode(to: encoder)
        }
    }
}

public struct ChoiceAnswer: Codable, Equatable, Sendable {
    public let selectedChoiceId: String?
    public let customResponse: String?
    public private(set) var note: String?
    public let scopes: [String]
    public private(set) var pins: [AnchoredPin]?
    public private(set) var candidateNotes: [CandidateNote]?
    public private(set) var flaggedPairIds: [String]?
    public private(set) var attachments: [ReplyAttachment]?
}

public struct AnchoredPin: Codable, Equatable, Sendable {
    public let number: UInt32
    public let candidateId: String
    public let attachmentId: AttachmentId
    public let attachmentDigest: ContentDigest
    public let point: NormalizedPoint
    public let frameMs: MediaCount?
    public let note: String?
}

public struct CandidateNote: Codable, Equatable, Sendable {
    public let candidateId: String
    public let attachmentDigest: ContentDigest
    public let text: String
}

public struct ResponseAnswer: Codable, Equatable, Sendable {
    public let text: String
    public let wrapUp: Bool
    public private(set) var attachments: [ReplyAttachment]?
}

public struct PermissionAnswer: Codable, Equatable, Sendable {
    public let decision: GrantDecision
}

public enum GrantDecision: Codable, Equatable, Sendable {
    case approve(Approval)
    case decline
    public init(from decoder: Decoder) throws {
        let tag = try WireTag(from: decoder)
        switch tag.kind {
        case "approve": self = try .approve(Approval(from: decoder))
        case "decline": self = .decline
        default: throw ContractError.unknownKind(tag.kind)
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case let .approve(value):
            try WireTag(kind: "approve").encode(to: encoder)
            try value.encode(to: encoder)
        case .decline:
            try WireTag(kind: "decline").encode(to: encoder)
        }
    }
}

public struct Approval: Codable, Equatable, Sendable {
    public let batchId: String
    public let batchRevision: UInt32
    public let batchDigest: ContentDigest
    public let totalCap: MoneyAmount
    public let expiresAt: Timestamp
}

public struct SubsetAnswer: Codable, Equatable, Sendable {
    public let selectedItemIds: [String]
    public let permittedAction: PermittedAction
}

public struct RankAnswer: Codable, Equatable, Sendable {
    public let result: RankingResult
    public private(set) var itemNotes: [MediaItemNote]?
}

public struct MediaItemNote: Codable, Equatable, Sendable {
    public let itemId: String
    public let attachmentDigest: ContentDigest
    public let playheadMs: MediaCount?
    public let point: NormalizedPoint?
    public let text: String
}

public enum RankingResult: Codable, Equatable, Sendable {
    case complete(Rankings)
    case earlyStop(PartialRankings)
    public init(from decoder: Decoder) throws {
        let tag = try WireTag(from: decoder)
        switch tag.kind {
        case "complete": self = try .complete(Rankings(from: decoder))
        case "earlyStop": self = try .earlyStop(PartialRankings(from: decoder))
        default: throw ContractError.unknownKind(tag.kind)
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case let .complete(value):
            try WireTag(kind: "complete").encode(to: encoder)
            try value.encode(to: encoder)
        case let .earlyStop(value):
            try WireTag(kind: "earlyStop").encode(to: encoder)
            try value.encode(to: encoder)
        }
    }
}

public struct Rankings: Codable, Equatable, Sendable {
    public let rankings: [Ranking]
}

public struct PartialRankings: Codable, Equatable, Sendable {
    public let feedback: String
    public let observations: [Ranking]
}

public struct Ranking: Codable, Equatable, Sendable {
    public let setId: String
    public let preference: Preference
}

public enum Preference: Codable, Equatable, Sendable {
    case ordered(Ordering)
    case noPreference
    case broken(BrokenItem)
    public init(from decoder: Decoder) throws {
        let tag = try WireTag(from: decoder)
        switch tag.kind {
        case "ordered": self = try .ordered(Ordering(from: decoder))
        case "noPreference": self = .noPreference
        case "broken": self = try .broken(BrokenItem(from: decoder))
        default: throw ContractError.unknownKind(tag.kind)
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case let .ordered(value):
            try WireTag(kind: "ordered").encode(to: encoder)
            try value.encode(to: encoder)
        case .noPreference:
            try WireTag(kind: "noPreference").encode(to: encoder)
        case let .broken(value):
            try WireTag(kind: "broken").encode(to: encoder)
            try value.encode(to: encoder)
        }
    }
}

public struct Ordering: Codable, Equatable, Sendable {
    public let variantIds: [String]
}

public struct RateAnswer: Codable, Equatable, Sendable {
    public let result: RatingResult
    public private(set) var itemNotes: [MediaItemNote]?
}

public enum RatingResult: Codable, Equatable, Sendable {
    case complete(Ratings)
    case earlyStop(PartialRatings)
    public init(from decoder: Decoder) throws {
        let tag = try WireTag(from: decoder)
        switch tag.kind {
        case "complete": self = try .complete(Ratings(from: decoder))
        case "earlyStop": self = try .earlyStop(PartialRatings(from: decoder))
        default: throw ContractError.unknownKind(tag.kind)
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case let .complete(value):
            try WireTag(kind: "complete").encode(to: encoder)
            try value.encode(to: encoder)
        case let .earlyStop(value):
            try WireTag(kind: "earlyStop").encode(to: encoder)
            try value.encode(to: encoder)
        }
    }
}

public struct Ratings: Codable, Equatable, Sendable {
    public let ratings: [Rating]
}

public struct PartialRatings: Codable, Equatable, Sendable {
    public let feedback: String
    public let observations: [Rating]
}

public struct Rating: Codable, Equatable, Sendable {
    public let itemId: String
    public let evaluation: Evaluation
}

public enum Evaluation: Codable, Equatable, Sendable {
    case rated(Score)
    case skippedNegative
    case broken(BrokenItem)
    public init(from decoder: Decoder) throws {
        let tag = try WireTag(from: decoder)
        switch tag.kind {
        case "rated": self = try .rated(Score(from: decoder))
        case "skippedNegative": self = .skippedNegative
        case "broken": self = try .broken(BrokenItem(from: decoder))
        default: throw ContractError.unknownKind(tag.kind)
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case let .rated(value):
            try WireTag(kind: "rated").encode(to: encoder)
            try value.encode(to: encoder)
        case .skippedNegative:
            try WireTag(kind: "skippedNegative").encode(to: encoder)
        case let .broken(value):
            try WireTag(kind: "broken").encode(to: encoder)
            try value.encode(to: encoder)
        }
    }
}

public struct Score: Codable, Equatable, Sendable {
    public let valueId: String
}

public struct BrokenItem: Codable, Equatable, Sendable {
    public let reason: String
}

public struct BuildAnswer: Codable, Equatable, Sendable {
    public let observedBuild: String
    public let checks: [CheckResult]
    public let disposition: Disposition
}

public struct CheckResult: Codable, Equatable, Sendable {
    public let id: String
    public let result: CheckStatus
    public let note: String?
    public let attachmentIds: [AttachmentId]
}

public enum CheckStatus: String, Codable, Sendable {
    case pass, fail, later, untouched
}

public enum Disposition: String, Codable, Sendable {
    case approved, rejected, needsChanges, later
}
