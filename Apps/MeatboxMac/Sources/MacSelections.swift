import Foundation
import MeatboxCore

struct MacSelections: Codable, Equatable {
    var custom = ""
    var wrapUp = false

    init() {}

    init(correcting answer: AnswerPayload, document: inout DraftDocument) throws {
        switch answer {
        case let .choice(value):
            document.selectedChoiceId = value.selectedChoiceId
            document.scopeExtensions = value.scopes
            custom = value.customResponse ?? ""
        case let .response(value):
            document.generalNote = value.text
            wrapUp = value.wrapUp
        case let .subset(value):
            document.scopeExtensions = value.selectedItemIds
        case .rank, .rate, .buildCheck:
            break
        default:
            throw InboxError.invalidAction("This answer cannot be corrected here.")
        }
    }

    var summary: [String] {
        [custom, wrapUp ? "Wrap up" : ""].filter { !$0.isEmpty }
    }

    func answer(for request: DecisionRequest, draft: DraftDocument) throws -> AnswerPayload {
        switch request.interaction {
        case let .choice(spec):
            let selected = draft.selectedChoiceId
            let response = selected == nil && spec.allowCustomResponse ? custom : nil
            return .choose(selected, custom: response, scopes: draft.scopeExtensions)
        case .response: return .respond(draft.generalNote ?? "", wrapUp: wrapUp)
        default: throw InboxError.invalidAction("No ordinary answer")
        }
    }
}

extension DraftDocument {
    func includes(_ scope: String) -> Bool {
        scopeExtensions.contains { $0.utf8.elementsEqual(scope.utf8) }
    }

    mutating func include(_ scope: String, _ included: Bool) {
        scopeExtensions.removeAll { $0.utf8.elementsEqual(scope.utf8) }
        if included {
            scopeExtensions.append(scope)
        }
    }
}
