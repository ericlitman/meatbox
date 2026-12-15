import Foundation

extension ChoiceAnswer {
    init(
        selectedChoiceId: String?, replyText: String?, scopes: [String], pins: [AnchoredPin]?,
        candidateNotes: [CandidateNote]?, flaggedPairIds: [String]?
    ) {
        let text = replyText?.hasText == true ? replyText : nil
        self.init(selectedChoiceId: selectedChoiceId,
                  customResponse: selectedChoiceId == nil ? text : nil,
                  note: selectedChoiceId == nil ? nil : text, scopes: scopes,
                  pins: pins?.isEmpty == false ? pins : nil,
                  candidateNotes: candidateNotes?.isEmpty == false ? candidateNotes : nil,
                  flaggedPairIds: flaggedPairIds?.isEmpty == false ? flaggedPairIds : nil)
    }
}

public extension DraftDocument {
    func reply(for request: DecisionRequest, wrapUp: Bool) -> AnswerPayload? {
        let payload: AnswerPayload
        switch request.interaction {
        case .choice:
            payload = .choose(selectedChoiceId, scopes: scopeExtensions, carrying: self)
        case .response:
            payload = .respond(replyText ?? "", wrapUp: wrapUp)
        default: return nil
        }
        return request.validReply(payload)
    }

    func sendHint(for request: DecisionRequest, correcting: Bool) -> String? {
        let hasNote = replyText?.hasText == true
        switch request.interaction {
        case let .choice(spec):
            let visual = request.reviewsVisually ? visualDraft : nil
            let selected = visual == nil ? selectedChoiceId : visual?.selectedChoiceId
            if selected == nil {
                if spec.allowCustomResponse {
                    return hasNote ? (correcting ? "Change your answer to update" : nil) :
                        "Select an option or write a note"
                }
                return spec.noteRequired == true ?
                    "Select an option and add a note" : "Select an option"
            }
            if spec.noteRequired == true, !hasNote {
                return "Add a note to send"
            }
            return correcting ? "Change your answer to update" : nil
        case .response:
            return hasNote ? (correcting ? "Change your answer to update" : nil) :
                "Write a response to send"
        default: return nil
        }
    }

    mutating func migrateLegacyReply(
        for request: DecisionRequest, custom: String? = nil, replacing earlier: String? = nil
    ) {
        if let reply = legacyReply(for: request, custom: custom) {
            replyText = reply
        } else if replyText == nil, earlier?.hasText == true {
            replyText = ""
        }
    }

    func legacyReply(for request: DecisionRequest, custom: String? = nil) -> String? {
        guard replyText == nil else { return nil }
        let response = item("response", digest: request.revision.contentDigest)?.note
        switch request.interaction {
        case .choice:
            guard selectedChoiceId == nil, visualDraft?.selectedChoiceId == nil else { return nil }
            return [visualDraft?.customResponse, response, custom].compactMap(\.self)
                .first(where: \.hasText)
        case .response:
            return response?.hasText == true ? response : nil
        default: return nil
        }
    }
}

public extension DecisionRequest {
    func validReply(_ payload: AnswerPayload) -> AnswerPayload? {
        InboxActionController.issues(for: payload, request: self,
                                     correcting: revision.state == .answered)
            .isEmpty ? payload : nil
    }
}

public extension AnswerPayload {
    static func choose(
        _ id: String?, scopes: [String], carrying draft: DraftDocument
    ) -> Self {
        let visual = draft.visualDraft
        return .choice(ChoiceAnswer(selectedChoiceId: id, replyText: draft.replyText,
                                    scopes: scopes, pins: visual?.pins,
                                    candidateNotes: visual?.candidateNotes,
                                    flaggedPairIds: visual?.flaggedPairIds))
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
            primary = spec.choices.first { $0.id.sameBytes(choice) }?.label ?? "Send response"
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
        if correcting, !request.changesAnswer(payload) {
            return [ValidationIssue(
                "unchanged",
                "/answer",
                "Answer unchanged.",
                "Edit the answer."
            )]
        }
        return issues(for: payload, request: correcting ? request.updating(.open) : request)
    }

    public func submit(
        _ payload: AnswerPayload,
        for request: DecisionRequest,
        correcting base: EventId?
    ) async throws {
        if let base {
            try await correct(payload, for: request, replacing: base)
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

    public func correct(
        _ payload: AnswerPayload, for request: DecisionRequest, replacing base: EventId
    ) async throws {
        guard request.replacedAnswer(since: base) == nil else {
            throw InboxError.invalidAction("Updated on another device")
        }
        guard request.canChangeAnswer(at: Date()), let old = request.recordedAnswer,
              request.changesAnswer(payload)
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
        if let thread = request.presentation.threadUrl {
            return thread.url
        }
        guard let link = request.returnRoute.verifiedConversationLink, let url = URL(string: link),
              url.user == nil, url.password == nil else { return nil }
        switch url.scheme {
        case "https", "t3": return url.host() == nil ? nil : url
        case "t3-thread": return ThreadURL.isT3Thread(link) ? url : nil
        default: return nil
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
