import Foundation

public enum TerminalOutcome: Codable, Equatable, Sendable {
    case answered(AnswerRecord)
    case cancelled
    case expired
    case superseded
    case handledElsewhere
    public init(from decoder: Decoder) throws {
        let tag = try WireTag(from: decoder)
        switch tag.kind {
        case "answered": self = try .answered(AnswerRecord(from: decoder))
        case "cancelled": self = .cancelled
        case "expired": self = .expired
        case "superseded": self = .superseded
        case "handledElsewhere": self = .handledElsewhere
        default: throw ContractError.unknownKind(tag.kind)
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case let .answered(value):
            try WireTag(kind: "answered").encode(to: encoder)
            try value.encode(to: encoder)
        case .cancelled:
            try WireTag(kind: "cancelled").encode(to: encoder)
        case .expired:
            try WireTag(kind: "expired").encode(to: encoder)
        case .superseded:
            try WireTag(kind: "superseded").encode(to: encoder)
        case .handledElsewhere:
            try WireTag(kind: "handledElsewhere").encode(to: encoder)
        }
    }
}

public struct AnswerRecord: Codable, Equatable, Sendable {
    public let eventId: EventId
    public let answeredAt: Timestamp
    public let submission: AnswerSubmission
}

public enum DeliveryState: String, Codable, Sendable {
    case saved, transportAccepted, acknowledged, retired
}

public struct EventEnvelope: Codable, Equatable, Sendable {
    public let eventId: EventId
    public let ownerConsumerId: ConsumerId
    public let conversationId: ConversationId
    public let supersedesEventId: EventId?
    public let delivery: DeliveryState
    public let payload: EventPayload
}

public enum EventPayload: Codable, Equatable, Sendable {
    case answer(AnswerRecord)
    case clarificationQuestion(ClarificationQuestion)
    case clarificationReply(ClarificationReply)
    case revisionUpdate(RevisionUpdate)
    case cancellation(CancellationRequest)
    public init(from decoder: Decoder) throws {
        let tag = try WireTag(from: decoder)
        switch tag.kind {
        case "answer": self = try .answer(AnswerRecord(from: decoder))
        case "clarificationQuestion": self =
            try .clarificationQuestion(ClarificationQuestion(from: decoder))
        case "clarificationReply": self = try .clarificationReply(ClarificationReply(from: decoder))
        case "revisionUpdate": self = try .revisionUpdate(RevisionUpdate(from: decoder))
        case "cancellation": self = try .cancellation(CancellationRequest(from: decoder))
        default: throw ContractError.unknownKind(tag.kind)
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case let .answer(value):
            try WireTag(kind: "answer").encode(to: encoder)
            try value.encode(to: encoder)
        case let .clarificationQuestion(value):
            try WireTag(kind: "clarificationQuestion").encode(to: encoder)
            try value.encode(to: encoder)
        case let .clarificationReply(value):
            try WireTag(kind: "clarificationReply").encode(to: encoder)
            try value.encode(to: encoder)
        case let .revisionUpdate(value):
            try WireTag(kind: "revisionUpdate").encode(to: encoder)
            try value.encode(to: encoder)
        case let .cancellation(value):
            try WireTag(kind: "cancellation").encode(to: encoder)
            try value.encode(to: encoder)
        }
    }
}

public struct EventAcknowledgement: Codable, Equatable, Sendable {
    public let eventId: EventId
    public let ownerConsumerId: ConsumerId
    public let conversationId: ConversationId
}

public struct Clarification: Codable, Equatable, Sendable {
    public let question: ClarificationQuestion
    public let reply: ClarificationReply?
}

public struct ClarificationQuestion: Codable, Equatable, Sendable {
    public let requestId: RequestId
    public let baseRevision: UInt32
    public let text: String
    @OmitEmpty public private(set) var marks: [ImageMark] = []

    public var lines: [String] {
        (text.isBlank ? [] : [text]) + marks.map { "\($0.number) · \($0.note)" }
    }
}

public struct ImageMark: Codable, Equatable, Sendable {
    public enum Area: Equatable, Sendable {
        case point(NormalizedPoint)
        case box(NormalizedBox)
    }

    enum CodingKeys: String, CodingKey {
        case number, attachmentId, attachmentDigest, point, box, note
    }

    public let number: UInt32
    public let attachmentId: AttachmentId
    public let attachmentDigest: ContentDigest
    public internal(set) var area: Area
    public internal(set) var note: String

    init(
        number: UInt32, attachmentId: AttachmentId, attachmentDigest: ContentDigest, area: Area,
        note: String
    ) {
        self.number = number
        self.attachmentId = attachmentId
        self.attachmentDigest = attachmentDigest
        self.area = area
        self.note = note
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        number = try container.decode(UInt32.self, forKey: .number)
        attachmentId = try container.decode(AttachmentId.self, forKey: .attachmentId)
        attachmentDigest = try container.decode(ContentDigest.self, forKey: .attachmentDigest)
        note = try container.decode(String.self, forKey: .note)
        let point = try container.decodeIfPresent(NormalizedPoint.self, forKey: .point)
        let box = try container.decodeIfPresent(NormalizedBox.self, forKey: .box)
        switch (point, box) {
        case let (point?, nil): area = .point(point)
        case let (nil, box?): area = .box(box)
        default: throw ContractError.invalid("mark")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(number, forKey: .number)
        try container.encode(attachmentId, forKey: .attachmentId)
        try container.encode(attachmentDigest, forKey: .attachmentDigest)
        switch area {
        case let .point(point): try container.encode(point, forKey: .point)
        case let .box(box): try container.encode(box, forKey: .box)
        }
        try container.encode(note, forKey: .note)
    }
}

public struct ClarificationReply: Codable, Equatable, Sendable {
    public let questionEventId: EventId
    public let text: String
    @OmitEmpty public private(set) var markAnswers: [MarkAnswer] = []

    func lines(text: String?) -> [String] {
        markAnswers.map { "\($0.number) · \($0.text)" } + (text.map { [$0] } ?? [])
    }
}

public struct MarkAnswer: Codable, Equatable, Sendable {
    public let number: UInt32
    public let text: String
}

public struct RevisionUpdate: Codable, Equatable, Sendable {
    public let requestId: RequestId
    public let baseRevision: UInt32
    public let replacement: DecisionRequest
}

public struct AnswerCorrection: Codable, Equatable, Sendable {
    public let supersedesEventId: EventId
    public let submission: AnswerSubmission
}

public struct CancellationRequest: Codable, Equatable, Sendable {
    public let requestId: RequestId
    public let baseRevision: UInt32
    public let reason: String
}

public struct DraftState: Codable, Equatable, Sendable {
    public let accountId: AccountId
    public let requestId: RequestId
    public let baseRevision: UInt32
    public let viewedItemId: String?
    public let selectedChoiceId: String?
    public let items: [ItemDraft]
    public let conflictCopies: [ItemDraft]
}

public struct ItemDraft: Codable, Equatable, Sendable {
    public let itemId: String
    public let attachmentDigest: ContentDigest
    public let note: String?
    public let pins: [NormalizedPoint]
    public let viewport: NormalizedPoint?
    public let playheadMs: MediaCount?
    public let ratingDraft: String?
}
