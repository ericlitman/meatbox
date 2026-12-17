import Foundation

public struct ValidationIssue: Equatable, Sendable {
    public let code: String
    public let path: String
    public let message: String
    public let fix: String

    init(_ code: String, _ path: String, _ message: String, _ fix: String) {
        self.code = code
        self.path = path
        self.message = message
        self.fix = fix
    }
}

public enum ContractCompatibility {
    public static func checkWriteSupport(_ request: VersionedDecisionRequest) -> [ValidationIssue] {
        switch request {
        case let .unsupported(value): [versionIssue(value.schemaVersion)]
        case let .supported(value): checkWriteSupport(value)
        }
    }

    static func versionIssue(_ version: UInt32) -> ValidationIssue {
        ValidationIssue("unsupported_schema_version", "/schemaVersion",
                        "Received schema version \(version).", "Upgrade or publish schema 1.")
    }

    public static func checkWriteSupport(_ request: DecisionRequest) -> [ValidationIssue] {
        var issues = [ValidationIssue]()
        if request.schemaVersion != MeatboxRuntime.schemaVersion {
            issues.append(versionIssue(request.schemaVersion))
        }
        for (index, feature) in request.requiredFeatures.enumerated() {
            issues.append(ValidationIssue("unsupported_feature", "/requiredFeatures/\(index)",
                                          "Unknown feature \(feature).", "Upgrade the client."))
        }
        let copy = request.presentation
        for (index, source) in copy.sources.enumerated() {
            guard !source.label.hasText || source.title?.hasText == false else { continue }
            issues.append(ValidationIssue("invalid_source", "/presentation/sources/\(index)",
                                          "Missing source text.",
                                          "Supply a label and omit an empty title."))
        }
        let context = [("ifWrong", copy.ifWrong), ("toUndo", copy.toUndo)]
        for (field, text) in context where text?.hasText == false {
            issues.append(ValidationIssue("empty_context", "/presentation/\(field)",
                                          "Empty context.", "Supply text or omit this field."))
        }
        if case let .unknown(action) = request.interaction {
            issues.append(ValidationIssue("unsupported_action", "/interaction/kind",
                                          "Unknown action \(action.kind).", "Upgrade the client."))
        }
        return issues
    }

    public static func validateAnswerPreFlight(
        request: DecisionRequest, submission: AnswerSubmission, now: Timestamp
    ) -> [ValidationIssue] {
        var issues = checkWriteSupport(request)
        let revision = request.revision
        if let expiry = revision.expiresAt, now >= expiry {
            issues.append(ValidationIssue("expired", "/revision/expiresAt",
                                          "Request expired.", "Request a fresh revision."))
        }
        if request.identity.requestId != submission.requestId {
            issues.append(ValidationIssue("request_mismatch", "/requestId",
                                          "Wrong request.", "Check the request ID."))
        }
        if revision.revision != submission.baseRevision {
            issues.append(ValidationIssue("stale_revision", "/baseRevision",
                                          "Stale answer.", "Reload this request."))
        }
        if revision.state != .open {
            let code = revision.state.isTerminal ? "already_terminal" : "not_open"
            issues.append(ValidationIssue(code, "/revision/state",
                                          "Request closed.", "Answer an open request."))
        }
        issues += authorityIssues(request)
        issues += request.evidenceIssues()
        if let issue = request.baselineIssue(for: submission.answer) {
            issues.append(issue)
        }
        let files = submission.answer.replyAttachments
        if !files.allSatisfy(\.isValid) || Set(files.map(\.digest)).count != files.count {
            issues.append(ValidationIssue("invalid_attachment", "/answer/attachments",
                                          "Invalid attachment.",
                                          "Use distinct files up to 100 MiB."))
        }
        issues += answerIssues(request, submission.answer)
        return issues
    }

    static func authorityIssues(_ request: DecisionRequest) -> [ValidationIssue] {
        var issues = [ValidationIssue]()
        switch request.interaction {
        case .unknown: break
        case let .permission(spec):
            issues += permissionIssues(request, spec)
        case .artifact:
            if request.authority.kind != .informational {
                issues.append(ValidationIssue("invalid_authority", "/authority/kind",
                                              "Artifact is informational.", "Use informational."))
            }
        default:
            if request.authority.kind != .advisoryDecision {
                issues.append(ValidationIssue("invalid_authority", "/authority/kind",
                                              "Only permission grants authority.",
                                              "Use advisoryDecision."))
            }
        }
        return issues
    }

    static func permissionIssues(
        _ request: DecisionRequest, _ spec: PermissionSpec
    ) -> [ValidationIssue] {
        var issues = [ValidationIssue]()
        if request.authority.kind != .explicitGrant {
            issues.append(ValidationIssue("invalid_authority", "/authority/kind",
                                          "Missing grant authority.", "Use explicitGrant."))
        }
        if !request.authority.explicitProjectConfirmed {
            issues.append(ValidationIssue("project_not_confirmed",
                                          "/authority/explicitProjectConfirmed",
                                          "Unconfirmed project.", "Confirm the project."))
        }
        if request.revision.expiresAt == nil {
            issues.append(ValidationIssue("missing_expiry", "/revision/expiresAt",
                                          "No expiry.", "Set an expiry."))
        }
        if spec.quantity == 0 {
            issues.append(ValidationIssue("invalid_quantity", "/interaction/quantity",
                                          "Empty batch.", "Specify at least one unit."))
        }
        if spec.immutableInputs.isEmpty {
            issues.append(ValidationIssue("missing_inputs", "/interaction/immutableInputs",
                                          "Missing inputs.", "Supply input hashes."))
        }
        let fields = [
            ("action", spec.action), ("executorId", spec.executorId), ("batchId", spec.batchId),
            ("unit", spec.unit), ("vendor", spec.vendor), ("payer", spec.payer),
            ("refusalOutcome", spec.refusalOutcome),
        ]
        for (key, value) in fields where !value.hasText {
            issues.append(ValidationIssue("empty_permission_field", "/interaction/\(key)",
                                          "Missing grant term.", "Specify the grant scope."))
        }
        if let cap = spec.perItemCap, !spec.withinCap(cap) {
            issues.append(ValidationIssue("invalid_cap", "/interaction/totalCap",
                                          "Invalid total cap.", "Check currency and quantity."))
        }
        return issues
    }

    static func answerIssues(
        _ request: DecisionRequest, _ answer: AnswerPayload
    ) -> [ValidationIssue] {
        let valid: Bool
        switch (request.interaction, answer) {
        case let (.choice(spec), .choice(value)):
            return spec.answerIssues(value, evidence: request.evidence)
        case let (.response(spec), .response(value)):
            valid = value.text.hasText && (!value.wrapUp || spec.allowWrapUp == true)
        case let (.permission(spec), .permission(value)):
            guard case let .approve(echo) = value.decision else { return [] }
            let validGrant = spec.matches(echo) && echo.expiresAt == request.revision.expiresAt
            return validGrant ? [] : [ValidationIssue("grant_mismatch", "/answer/decision",
                                                      "Grant terms changed.",
                                                      "Echo the batch, cap and expiry.")]
        case let (.subset(spec), .subset(value)):
            valid = value.selectedItemIds.validSubset(of: spec.items.map(\.id))
        case let (.rank(spec), .rank(value)):
            valid = spec.accepts(value.result) && spec.sets.flatMap(\.variants)
                .accepts(value.itemNotes)
        case let (.rate(spec), .rate(value)):
            valid = spec.accepts(value.result) && spec.items.accepts(value.itemNotes)
        case let (.buildCheck(spec), .buildCheck(value)): return spec.issues(value)
        case (.unknown, _): return []
        default:
            return [ValidationIssue("answer_kind_mismatch", "/answer/kind",
                                    "Wrong answer kind.",
                                    "Match the interaction. Artifacts cannot be answered.")]
        }
        return valid ? [] : [invalidAnswer]
    }

    static let invalidAnswer = ValidationIssue("invalid_answer", "/answer",
                                               "Invalid answer.",
                                               "Use this revision’s options and completion rules.")
}

public extension RequestState {
    var isTerminal: Bool {
        switch self {
        case .answered, .cancelled, .expired, .superseded, .handledElsewhere: true
        default: false
        }
    }
}

public extension ItemDraft {
    func isStale(against digest: ContentDigest) -> Bool {
        attachmentDigest != digest
    }
}

public extension EventEnvelope {
    func validateAcknowledgement(_ ack: EventAcknowledgement) -> ValidationIssue? {
        if ownerConsumerId != ack.ownerConsumerId || conversationId != ack.conversationId {
            return ValidationIssue("consumer_ownership_mismatch", "/ownerConsumerId",
                                   "Wrong consumer or conversation.",
                                   "Use the original owner and conversation.")
        }
        if eventId != ack.eventId {
            return ValidationIssue("event_mismatch", "/eventId",
                                   "Wrong event.", "Echo the original event ID.")
        }
        return nil
    }
}
