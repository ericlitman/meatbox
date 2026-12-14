import Foundation

public extension AnswerPayload {
    static func choose(
        _ id: String?, custom: String? = nil, scopes: [String], carrying draft: DraftDocument
    ) -> Self {
        let visual = draft.visualDraft
        func kept<Value>(_ values: [Value]?) -> [Value]? {
            values?.isEmpty == false ? values : nil
        }
        return .choice(ChoiceAnswer(selectedChoiceId: id, customResponse: custom, scopes: scopes,
                                    pins: kept(visual?.pins),
                                    candidateNotes: kept(visual?.candidateNotes),
                                    flaggedPairIds: kept(visual?.flaggedPairIds)))
    }

    static func respond(_ text: String, wrapUp: Bool = false) -> Self {
        .response(ResponseAnswer(text: text, wrapUp: wrapUp))
    }
}

public struct AskBackComposerModel: Sendable {
    public var text: String
    public var anchors: [AttachmentId]

    public init(text: String, anchors: [AttachmentId] = []) {
        self.text = text
        self.anchors = anchors
    }

    public func preview(for request: DecisionRequest) throws -> [Attachment] {
        guard !request.blinded || anchors.isEmpty else {
            throw InboxError.invalidAction("blind evidence")
        }
        let shared = request.evidence.attachments.filter { anchors.contains($0.id) }
        guard shared.count == anchors.count else { throw InboxError.invalidAction("anchors") }
        return shared
    }
}

public struct DecisionActionPresenter: Sendable {
    public let primary: String
    public let allowsGenericKeyboardSubmit: Bool

    public init(_ request: DecisionRequest, choice: String? = nil) {
        allowsGenericKeyboardSubmit = InteractionKind(request.interaction) != .permission
        switch request.interaction {
        case let .choice(spec):
            primary = spec.choices.first { $0.id == choice }?.label ?? "Send response"
        case .permission: primary = "Approve once"
        case .subset: primary = "Recheck selection"
        case .rank: primary = "Send ranking"
        case .rate: primary = "Send ratings"
        case .buildCheck: primary = "Send checks"
        case .response: primary = "Send response"
        case .artifact, .unknown: primary = "View"
        }
    }
}

public struct InboxActionController: Sendable {
    private let engine: SyncEngine

    public init(engine: SyncEngine) {
        self.engine = engine
    }

    public static func issues(
        for payload: AnswerPayload,
        request: DecisionRequest
    ) -> [ValidationIssue] {
        guard InteractionKind(request.interaction) != .permission else {
            return [ValidationIssue("live_confirmation", "/interaction",
                                    "Permission needs live confirmation.",
                                    "Confirm the permission instead.")]
        }
        return AnswerSubmission.issues(payload, for: request)
    }

    public static func issues(
        for payload: AnswerPayload,
        request: DecisionRequest,
        correcting: Bool
    ) -> [ValidationIssue] {
        issues(for: payload, request: correcting ? request.updating(.open) : request)
    }

    public func submit(
        _ payload: AnswerPayload,
        for request: DecisionRequest,
        correcting: Bool
    ) async throws {
        if correcting {
            try await correct(payload, for: request)
        } else {
            try await answer(payload, for: request)
        }
    }

    public func answer(_ payload: AnswerPayload, for request: DecisionRequest) async throws {
        guard InteractionKind(request.interaction) != .permission else {
            throw InboxError.invalidAction("live confirmation")
        }
        let answer = try AnswerSubmission.checked(payload, for: request)
        try await engine.enqueue(PendingSubmission(operation: .answer(answer)), request: request)
    }

    public func confirmPermission(for request: DecisionRequest, approveOnce: Bool) async throws {
        guard case let .permission(spec) = request.interaction,
              let expires = request.revision.expiresAt
        else {
            throw InboxError.invalidAction("permission")
        }
        let approval = Approval(batchId: spec.batchId, batchRevision: spec.batchRevision,
                                batchDigest: spec.batchDigest, totalCap: spec.totalCap,
                                expiresAt: expires)
        let value = PermissionAnswer(decision: approveOnce ? .approve(approval) : .decline)
        let answer = try AnswerSubmission.checked(.permission(value), for: request)
        try await engine.confirm(PendingSubmission(operation: .answer(answer)), request: request)
    }

    public func correct(_ payload: AnswerPayload, for request: DecisionRequest) async throws {
        guard request.revision.state == .answered, case let .answered(old) = request.outcome,
              InteractionKind(request.interaction) != .permission
        else {
            throw InboxError.invalidAction("not correctable")
        }
        let answer = try AnswerSubmission.checked(payload, for: request.updating(.open))
        let correction = AnswerCorrection(supersedesEventId: old.eventId, submission: answer)
        try await engine.enqueue(
            PendingSubmission(operation: .correct(correction)),
            request: request
        )
    }

    public func askBack(
        _ message: AskBackComposerModel,
        for request: DecisionRequest
    ) async throws {
        guard request.revision.state == .open, message.text.hasText,
              request.revision.expiresAt.map({ $0.date > Date() }) != false,
              ContractCompatibility.checkWriteSupport(request).isEmpty
        else {
            throw InboxError.invalidAction("clarification")
        }
        _ = try message.preview(for: request)
        let question = ClarificationQuestion(requestId: request.identity.requestId,
                                             baseRevision: request.revision.revision,
                                             text: message.text)
        let pending = try PendingSubmission(operation: .askBack(question, message.anchors,
                                                                IdempotencyKey(UUID().uuidString)))
        try await engine.enqueue(pending, request: request)
    }

    public func snooze(_ id: RequestId, until: Date?) async throws {
        try await engine.snooze(id, until: until)
    }

    public func mute(_ project: ProjectId, muted: Bool) async throws {
        try await engine.mute(project, muted: muted)
    }

    public static func copyLink(for request: DecisionRequest) throws -> URL {
        var parts = URLComponents()
        parts.scheme = "meatbox"
        parts.host = "request"
        parts.queryItems = [
            URLQueryItem(name: "account", value: request.authority.recipientId.stringValue),
            URLQueryItem(name: "id", value: request.identity.requestId.stringValue),
        ]
        guard let url = parts.url else { throw URLError(.badURL) }
        return url
    }

    public static func resolve(_ url: URL, account: AccountId) throws -> RequestId {
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        guard url.scheme == "meatbox", url.host() == "request", query?.count == 2,
              query?.first(where: { $0.name == "account" })?.value == account.stringValue,
              let id = query?.first(where: { $0.name == "id" })?.value
        else { throw InboxError.wrongAccount }
        return try RequestId(id)
    }

    public static func openSource(for request: DecisionRequest) -> URL? {
        guard let link = request.returnRoute.verifiedConversationLink, let url = URL(string: link),
              url.user == nil, url.password == nil else { return nil }
        switch url.scheme {
        case "https", "t3": return url.host() == nil ? nil : url
        case "t3-thread": return isT3Thread(link) ? url : nil
        default: return nil
        }
    }

    private static func isT3Thread(_ link: String) -> Bool {
        let prefix = "t3-thread://v2/"
        guard link.hasPrefix(prefix) else { return false }
        let ids = link.dropFirst(prefix.count)
            .split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        return ids.count == 2 && ids.allSatisfy(isCanonicalSegment)
    }

    private static func isCanonicalSegment(_ segment: Substring) -> Bool {
        guard !["", ".", ".."].contains(segment) else { return false }
        var bytes = segment.utf8
        while let byte = bytes.popFirst() {
            if isUnreserved(byte) {
                continue
            }
            guard byte == UInt8(ascii: "%"),
                  let high = bytes.popFirst().flatMap(upperHexValue),
                  let low = bytes.popFirst().flatMap(upperHexValue)
            else { return false }
            let decoded = high << 4 | low
            guard (0x21 ... 0x7E).contains(decoded), !isUnreserved(decoded) else { return false }
        }
        return true
    }

    private static func isUnreserved(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "A") ... UInt8(ascii: "Z"), UInt8(ascii: "a") ... UInt8(ascii: "z"),
             UInt8(ascii: "0") ... UInt8(ascii: "9"):
            true
        default:
            "-._~".utf8.contains(byte)
        }
    }

    private static func upperHexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case UInt8(ascii: "0") ... UInt8(ascii: "9"): byte - UInt8(ascii: "0")
        case UInt8(ascii: "A") ... UInt8(ascii: "F"): byte - UInt8(ascii: "A") + 10
        default: nil
        }
    }
}

public extension AnswerSubmission {
    static func checked(_ answer: AnswerPayload, for request: DecisionRequest) throws -> Self {
        let issues = issues(answer, for: request)
        guard issues.isEmpty else { throw InboxError.preflight(issues) }
        return try AnswerSubmission(requestId: request.identity.requestId,
                                    baseRevision: request.revision.revision,
                                    idempotencyKey: IdempotencyKey(UUID().uuidString),
                                    answer: answer)
    }
}

extension AnswerSubmission {
    static func issues(_ answer: AnswerPayload, for request: DecisionRequest) -> [ValidationIssue] {
        do {
            let value = try AnswerSubmission(requestId: request.identity.requestId,
                                             baseRevision: request.revision.revision,
                                             idempotencyKey: IdempotencyKey("preflight"),
                                             answer: answer)
            return try ContractCompatibility.validateAnswerPreFlight(
                request: request, submission: value, now: Timestamp.instant(Date())
            )
        } catch {
            return [ValidationIssue("invalid_answer", "/answer", "Answer is not valid.",
                                    "Check the answer.")]
        }
    }
}
