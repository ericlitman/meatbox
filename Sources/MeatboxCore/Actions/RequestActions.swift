import Foundation

extension ChoiceAnswer {
    init(
        selectedChoiceId: String?, replyText: String?, scopes: [String], pins: [AnchoredPin]?,
        candidateNotes: [CandidateNote]?, flaggedPairIds: [String]?,
        attachments: [ReplyAttachment] = []
    ) {
        let text = replyText?.hasText == true ? replyText : nil
        self.init(selectedChoiceId: selectedChoiceId,
                  customResponse: selectedChoiceId == nil ? text : nil,
                  note: selectedChoiceId == nil ? nil : text, scopes: scopes,
                  pins: pins?.isEmpty == false ? pins : nil,
                  candidateNotes: candidateNotes?.isEmpty == false ? candidateNotes : nil,
                  flaggedPairIds: flaggedPairIds?.isEmpty == false ? flaggedPairIds : nil,
                  attachments: attachments.isEmpty ? nil : attachments)
    }
}

public extension DraftDocument {
    func reply(for request: DecisionRequest, wrapUp: Bool) -> AnswerPayload? {
        let payload: AnswerPayload
        switch request.interaction {
        case .choice:
            payload = .choose(selectedChoiceId, scopes: scopeExtensions, carrying: self)
        case .response:
            payload = .respond(replyText ?? "", wrapUp: wrapUp, attachments: replyAttachments)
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
                                    flaggedPairIds: visual?.flaggedPairIds,
                                    attachments: draft.replyAttachments))
    }

    static func respond(
        _ text: String, wrapUp: Bool = false, attachments: [ReplyAttachment] = []
    ) -> Self {
        .response(ResponseAnswer(text: text, wrapUp: wrapUp,
                                 attachments: attachments.isEmpty ? nil : attachments))
    }
}

public struct AskBackComposerModel: Equatable, Sendable {
    public var text: String
    public var anchors: [AttachmentId]
    public var marks: [ImageMark]
    public var goBackTo: UInt32?

    public init(
        text: String, anchors: [AttachmentId] = [], marks: [ImageMark] = [],
        goBackTo: UInt32? = nil
    ) {
        self.text = text
        self.anchors = anchors
        self.marks = marks
        self.goBackTo = goBackTo
    }

    public func preview(for request: DecisionRequest) throws -> [Attachment] {
        guard !request.blinded || (anchors.isEmpty && marks.isEmpty) else {
            throw InboxError.invalidAction("Files can’t be shared from a blind review.")
        }
        let shared = request.evidence.attachments.filter { anchors.contains($0.id) }
        guard shared.count == anchors.count
        else { throw InboxError.invalidAction("An attached file is no longer available.") }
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

public struct RequestDeepLink: Equatable, Hashable, Sendable {
    public let accountId: AccountId
    public let requestId: RequestId

    init(pairs raw: String) throws {
        let pairs = raw.split(separator: "&", omittingEmptySubsequences: false)
        guard pairs.count == 2 else { throw URLError(.badURL) }
        var fields: [Substring: String] = [:]
        for pair in pairs {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, let value = parts[1].removingPercentEncoding else {
                throw URLError(.badURL)
            }
            fields[parts[0]] = value
        }
        guard let account = fields["account"], let id = fields["id"],
              let accountId = try? AccountId(account), let requestId = try? RequestId(id)
        else { throw URLError(.badURL) }
        self.accountId = accountId
        self.requestId = requestId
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
            throw InboxError.invalidAction("Refresh and confirm this permission again.")
        }
        let answer = try AnswerSubmission.checked(payload, for: request)
        try await engine.enqueue(PendingSubmission(operation: .answer(answer)), request: request)
    }

    public func confirmPermission(for request: DecisionRequest, approveOnce: Bool) async throws {
        guard case let .permission(spec) = request.interaction,
              let expires = request.revision.expiresAt
        else {
            throw InboxError.invalidAction(
                "This permission can’t be confirmed. Refresh and try again."
            )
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
            throw InboxError.invalidAction("This answer can’t be changed.")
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
        guard request.revision.state == .open,
              message.text.hasText || !message.marks.isEmpty,
              message.marks.allSatisfy(\.note.hasText),
              request.revision.expiresAt.map({ $0.date > Date() }) != false,
              ContractCompatibility.checkWriteSupport(request).isEmpty
        else {
            throw InboxError.invalidAction("This question can’t be sent. Refresh and try again.")
        }
        _ = try message.preview(for: request)
        let question = ClarificationQuestion(requestId: request.identity.requestId,
                                             baseRevision: request.revision.revision,
                                             text: message.text, marks: message.marks)
        let key = try IdempotencyKey(UUID().uuidString)
        let pending = PendingSubmission(operation: .askBack(question, message.anchors, key),
                                        goBackTo: message.goBackTo)
        try await engine.enqueue(pending, request: request)
    }

    public func stopWaiting(for request: DecisionRequest) async throws {
        guard request.revision.state == .waitingForReply,
              request.revision.expiresAt.map({ $0.date > Date() }) != false,
              ContractCompatibility.checkWriteSupport(request).isEmpty
        else {
            throw InboxError.invalidAction("This request is no longer waiting for a reply.")
        }
        let pending = try PendingSubmission(operation: .stopWaiting(
            request.identity.requestId, request.revision.revision,
            IdempotencyKey(UUID().uuidString)
        ))
        try await engine.enqueue(pending, request: request)
    }

    public func clearRecentHistory(_ rows: [PendingDecisionSummary]) async throws {
        guard rows.allSatisfy({ $0.accountId == engine.drafts.account.accountId }) else {
            throw InboxError.wrongAccount
        }
        try await engine.clearRecentHistory(rows.compactMap(\.settledIdentity))
    }

    public func undoClearRecentHistory() async throws {
        try await engine.undoClearRecentHistory()
    }

    public func snooze(_ id: RequestId, until: Date?) async throws {
        try await engine.snooze(id, until: until)
    }

    public func mute(_ project: ProjectId, muted: Bool) async throws {
        try await engine.mute(project, muted: muted)
    }

    private static func requestLink(_ request: DecisionRequest, prefix: String) throws -> URL {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._*"))
        guard let account = request.authority.recipientId.stringValue
            .addingPercentEncoding(withAllowedCharacters: allowed),
            let id = request.identity.requestId.stringValue
            .addingPercentEncoding(withAllowedCharacters: allowed),
            let url = URL(string: "\(prefix)account=\(account)&id=\(id)")
        else { throw URLError(.badURL) }
        return url
    }

    public static func cardLink(for request: DecisionRequest) throws -> URL {
        try requestLink(request, prefix: "meatbox://request?")
    }

    public static func copyLink(for request: DecisionRequest) throws -> URL {
        try requestLink(request, prefix: "https://meatbox.app/request#")
    }

    public static func parseRequestLink(_ url: URL) throws -> RequestDeepLink {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.user == nil, parts.password == nil, parts.port == nil
        else { throw URLError(.badURL) }
        let query = parts.percentEncodedQuery
        let fragment = parts.percentEncodedFragment
        switch (parts.scheme?.lowercased(), parts.host?.lowercased(), parts.percentEncodedPath) {
        case ("meatbox", "request", ""), ("meatbox", "request", "/"):
            guard fragment == nil else { throw URLError(.badURL) }
        case ("https", "meatbox.app", "/request"), ("https", "meatbox.app", "/request/"):
            guard query == nil || fragment == nil else { throw URLError(.badURL) }
        default:
            throw URLError(.badURL)
        }
        guard let raw = fragment ?? query else { throw URLError(.badURL) }
        return try RequestDeepLink(pairs: raw)
    }

    public static func resolve(_ url: URL, account: AccountId) throws -> RequestId {
        guard let link = try? parseRequestLink(url), link.accountId == account else {
            throw InboxError.wrongAccount
        }
        return link.requestId
    }

    public func ensureConversation(for requestId: RequestId) async throws -> URL {
        try await engine.ensureConversation(for: requestId)
    }

    public static func openSource(for request: DecisionRequest) -> URL? {
        if let thread = request.presentation.threadUrl {
            return thread.url
        }
        return request.returnRoute.verifiedConversationLink.flatMap(conversationURL)
    }

    static func conversationURL(_ link: String) -> URL? {
        guard let url = URL(string: link, encodingInvalidCharacters: false),
              url.user == nil, url.password == nil,
              let host = url.host(), !host.isEmpty else { return nil }
        switch url.scheme {
        case "https", "t3": return url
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
