import Foundation

public struct DecisionRequest: Codable, Equatable, Sendable {
    public let schemaVersion: UInt32
    @OmitEmpty public private(set) var requiredFeatures: [String]
    public let identity: Identity
    public let revision: Revision
    public let presentation: Presentation
    public let evidence: Evidence
    public let authority: Authority
    public let returnRoute: ReturnRoute
    public let interaction: InteractionSpec
    @OmitEmpty public private(set) var clarifications: [Clarification]
    public let outcome: TerminalOutcome?
}

public struct Identity: Codable, Equatable, Sendable {
    public let requestId: RequestId
    public let workspaceId: WorkspaceId
    public let projectId: ProjectId
    public let conversationId: ConversationId
}

public struct Revision: Codable, Equatable, Sendable {
    public let revision: UInt32
    public let state: RequestState
    public let receivedAt: Timestamp
    public let updatedAt: Timestamp
    public let expiresAt: Timestamp?
    public let contentDigest: ContentDigest
    public let changeSummary: String?
    public let invalidatedIds: [String]?
}

public enum RequestState: String, Codable, Sendable {
    case staged, open, waitingForReply, reference, answered, cancelled, expired, superseded,
         handledElsewhere
}

public struct Presentation: Codable, Equatable, Sendable {
    public let title: String?
    public let summary: String?
    public let question: String
    public let lead: String?
    public let context: String?
    public let whatWaits: String?
    public let projectDisplay: String
    public let provenance: String?
    public let threadUrl: ThreadURL?
    @OmitEmpty public private(set) var sources: [SourceReference]
    public let ifWrong: String?
    public let toUndo: String?
}

public enum SourceReferenceKind: String, Codable, Sendable {
    case issue
    case pullRequest
}

public struct SourceReference: Codable, Equatable, Sendable {
    public let kind: SourceReferenceKind
    public let label: String
    public let title: String?
    public let url: SourceURL
}

public struct Evidence: Codable, Equatable, Sendable {
    public let declaredItemCount: UInt32?
    public let attachments: [Attachment]
}

public struct Attachment: Codable, Equatable, Sendable {
    public internal(set) var id: AttachmentId
    public let mediaType: String
    public let label: String?
    public let accessibleDescription: String
    public let asOf: Timestamp?
    public let widthPx: UInt32?
    public let heightPx: UInt32?
    public let durationMs: MediaCount?
    public let blindSafe: Bool
    public let availability: Availability
    public private(set) var webBrief: WebBriefMetadata?
    public private(set) var peaks: [UInt8]?
    public private(set) var transcriptAttachmentId: AttachmentId?
}

public struct WebBriefMetadata: Codable, Equatable, Sendable {
    public let desktopPreferred: Bool
    public let minimumWidthPt: UInt32?
    public let mobileSummary: String?
    public let allowedFocusIds: [String]
}

public enum Availability: Codable, Equatable, Sendable {
    case present(PresentMedia)
    case missing(MissingMedia)
    public init(from decoder: Decoder) throws {
        let tag = try WireTag(from: decoder)
        switch tag.kind {
        case "present": self = try .present(PresentMedia(from: decoder))
        case "missing": self = try .missing(MissingMedia(from: decoder))
        default: throw ContractError.unknownKind(tag.kind)
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case let .present(value):
            try WireTag(kind: "present").encode(to: encoder)
            try value.encode(to: encoder)
        case let .missing(value):
            try WireTag(kind: "missing").encode(to: encoder)
            try value.encode(to: encoder)
        }
    }
}

public struct PresentMedia: Codable, Equatable, Sendable {
    public let digest: ContentDigest
    public let byteSize: MediaCount
}

public struct MissingMedia: Codable, Equatable, Sendable {
    public let reason: String
}

public struct Authority: Codable, Equatable, Sendable {
    public let recipientId: AccountId
    public let publisherId: PublisherId
    public let kind: AuthorityKind
    public let explicitProjectConfirmed: Bool
}

public enum AuthorityKind: String, Codable, Sendable {
    case informational, advisoryDecision, explicitGrant
}

public struct ReturnRoute: Codable, Equatable, Sendable {
    public let routeRevision: UInt32
    public let ownerConsumerId: ConsumerId
    public let verifiedConversationLink: String?
    public let transport: Transport
}

public enum Transport: String, Codable, Sendable {
    case t3Thread, webhook, outboundConsumer, pollOnly
}
