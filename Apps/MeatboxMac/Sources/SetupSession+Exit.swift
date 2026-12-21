import Foundation

extension SetupSession {
    var inProgress: Bool {
        busy || (step != .launch && step != .complete)
    }

    var link: Bool {
        pairing.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("meatbox:")
    }

    func leave() {
        if step == .complete {
            step = .launch
        }
    }
}
