import Foundation
import MeatboxCore

struct MacSelections: Codable, Equatable {
    var custom: String?
    var wrapUp = false

    init() {}

    init(correcting answer: AnswerPayload) throws {
        switch answer {
        case let .response(value):
            wrapUp = value.wrapUp
        case .choice, .subset, .rank, .rate, .buildCheck:
            break
        default:
            throw InboxError.invalidAction("This answer can’t be changed here.")
        }
    }

    var summary: [String] {
        [custom ?? "", wrapUp ? "Wrap up" : ""].filter { !$0.isEmpty }
    }
}
