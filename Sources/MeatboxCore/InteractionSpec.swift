import Foundation

public enum InteractionSpec: Codable, Equatable, Sendable {
    case choice(ChoiceSpec)
    case response(ResponseSpec)
    case artifact(ArtifactSpec)
    case permission(PermissionSpec)
    case subset(SubsetSpec)
    case rank(RankSpec)
    case rate(RateSpec)
    case buildCheck(BuildCheckSpec)
    case unknown(UnknownInteraction)
    public init(from decoder: Decoder) throws {
        let tag = try WireTag(from: decoder)
        switch tag.kind {
        case "choice": self = try .choice(ChoiceSpec(from: decoder))
        case "response": self = try .response(ResponseSpec(from: decoder))
        case "artifact": self = try .artifact(ArtifactSpec(from: decoder))
        case "permission": self = try .permission(PermissionSpec(from: decoder))
        case "subset": self = try .subset(SubsetSpec(from: decoder))
        case "rank": self = try .rank(RankSpec(from: decoder))
        case "rate": self = try .rate(RateSpec(from: decoder))
        case "buildCheck": self = try .buildCheck(BuildCheckSpec(from: decoder))
        default: self = try .unknown(UnknownInteraction(from: decoder))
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
        case let .artifact(value):
            try WireTag(kind: "artifact").encode(to: encoder)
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

public struct ChoiceSpec: Codable, Equatable, Sendable {
    public let choices: [Choice]
    public let allowCustomResponse: Bool
    public let optionalScopes: [String]
    public let recommendedChoiceId: String?
    public let wrapUpChoiceId: String?
    public private(set) var noteRequired: Bool?
    public private(set) var comparisonManifest: ComparisonManifest?

    public var orderedChoices: [Choice] {
        guard let recommendedChoiceId, let first = candidate(recommendedChoiceId) else {
            return choices
        }
        return [first] + choices.filter { !$0.id.sameBytes(recommendedChoiceId) }
    }
}

public struct ComparisonManifest: Codable, Equatable, Sendable {
    public let pairs: [ComparisonPair]
}

public struct ComparisonPair: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let beforeAttachmentId: AttachmentId?
    public let afterAttachmentId: AttachmentId?
    public let isException: Bool
    public let exceptionSummary: String?
}

public struct Choice: Codable, Equatable, Sendable {
    public let id: String
    public let label: String
    public let effect: String
    public let attachmentIds: [AttachmentId]
    public let nonBindingEstimate: NonBindingEstimate?
    public private(set) var requiresFullCoverage: Bool?
}

public struct NonBindingEstimate: Codable, Equatable, Sendable {
    public let priceRange: String?
    public let timeEstimate: String?
    public let tradeoff: String?
}

public struct ResponseSpec: Codable, Equatable, Sendable {
    public let promptHint: String?
    public let suggestedNextSteps: [String]?
    public let allowWrapUp: Bool?
}

public struct ArtifactSpec: Codable, Equatable, Sendable {
    public let whatChanged: String
    public let sourceSummary: String?
}

public struct PermissionSpec: Codable, Equatable, Sendable {
    public let action: String
    public let executorId: String
    public let batchId: String
    public let batchRevision: UInt32
    public let batchDigest: ContentDigest
    public let payer: String
    public let vendor: String
    public let unit: String
    public let quantity: UInt32
    public let immutableInputs: [ContentDigest]
    public let perItemCap: MoneyAmount?
    public let totalCap: MoneyAmount
    public let feesIncluded: Bool
    public let maxRetries: UInt32
    public let refusalOutcome: String
}

public struct SubsetSpec: Codable, Equatable, Sendable {
    public let measurementTime: Timestamp
    public let baseline: MeasuredQuantity
    public let target: MeasuredQuantity
    public let maximumGain: MeasuredQuantity
    public let maximumIsUpperBound: Bool
    public let sharedBlocksNote: String?
    public let exclusions: [String]?
    public let permittedAction: PermittedAction
    public let items: [SubsetItem]
}

public enum PermittedAction: String, Codable, Sendable {
    case recheck
}

public struct SubsetItem: Codable, Equatable, Sendable {
    public let id: String
    public let paths: [String]
    public let estimatedGain: MeasuredQuantity
    public let survives: String
    public let recovery: String
}

public struct RankSpec: Codable, Equatable, Sendable {
    public let sourceRevision: UInt32
    public let blind: Bool
    public let completion: Completion
    public let allowNoPreference: Bool
    public let permittedExceptions: [String]
    public let sets: [RankSet]
}

public enum Completion: String, Codable, Sendable {
    case all, allowEarlyStop
}

public struct RankSet: Codable, Equatable, Sendable {
    public let id: String
    public let variants: [StudyItem]
}

public struct StudyItem: Codable, Equatable, Sendable {
    public let id: String
    public let displayLabel: String
    public let attachmentId: AttachmentId
    public let attachmentDigest: ContentDigest
}

public struct RateSpec: Codable, Equatable, Sendable {
    public let sourceRevision: UInt32
    public let blind: Bool
    public let completion: Completion
    public let scale: [ScaleValue]
    public let allowNegativeSkip: Bool
    public let permittedExceptions: [String]
    public let items: [StudyItem]
}

public struct ScaleValue: Codable, Equatable, Sendable {
    public let id: String
    public let label: String
    public let meaning: String
}

public struct BuildCheckSpec: Codable, Equatable, Sendable {
    public let requiredBuild: String
    public let checks: [BuildCheck]
    public let previousLaterFromBuild: String?
    public private(set) var appLinkUrl: String?
}

public struct BuildCheck: Codable, Equatable, Sendable {
    public let id: String
    public let label: String
}
