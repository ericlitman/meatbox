import Foundation

public struct InboxSummaryInput: Equatable, Sendable {
    static let spendingAction = "Review the spending request"
    static let genericAction = "Review the request"

    let fallback: String

    init(_ row: PendingDecisionSummary, request: DecisionRequest) {
        let action = Self.action(request)
        let title = SummaryGrounding.singleLine(row.title)
        if case let .permission(spec) = request.interaction {
            fallback = SummaryGrounding.permissionFallback(
                spec, blinded: request.blinded, action: action
            )
            return
        }
        if request.blinded {
            fallback = action
            return
        }
        let question = SummaryGrounding.singleLine(request.presentation.question)
        let candidates: [String?] = SummaryGrounding.duplicates(question, title)
            ? [request.presentation.lead, row.summary]
            : [request.presentation.question]
        fallback = SummaryGrounding.groundedFallback(
            title: title,
            candidates: candidates,
            action: action
        )
    }

    public enum StudyUnit {
        case items
        case sets(blind: Bool)
    }

    public static func studyCountText(_ count: Int, unit: StudyUnit) -> String {
        let noun = switch unit {
        case .items: "item"
        case let .sets(blind): blind ? "blind set" : "set"
        }
        return "\(count) \(count == 1 ? noun : "\(noun)s")"
    }

    private static func action(_ request: DecisionRequest) -> String {
        switch request.interaction {
        case let .choice(spec):
            let count = spec.choices.count
            let options = count == 1 ? "option" : "options"
            return request.reviewsVisually ? "Compare \(count) visual \(options)" :
                "Choose from \(count) \(options)"
        case let .rank(spec):
            return "Rank \(studyCountText(spec.sets.count, unit: .sets(blind: spec.blind)))"
        case let .rate(spec): return "Rate \(studyCountText(spec.items.count, unit: .items))"
        case let .buildCheck(spec):
            let count = spec.checks.count
            return "Review \(count) \(count == 1 ? "build check" : "build checks")"
        case .response: return "Write a short reply"
        case .permission: return spendingAction
        case .subset: return "Select items to include"
        case .artifact: return "Review the attachment"
        case .unknown: return genericAction
        }
    }
}

public enum InboxRowSummaries {
    public static func text(
        for row: PendingDecisionSummary,
        request: DecisionRequest?
    ) -> String? {
        guard row.section == .toAnswer else { return nil }
        guard let request else {
            guard row.kind != .permission else { return InboxSummaryInput.spendingAction }
            return SummaryGrounding.groundedFallback(
                title: row.title,
                candidates: [row.summary],
                action: InboxSummaryInput.genericAction
            )
        }
        return InboxSummaryInput(row, request: request).fallback
    }
}
