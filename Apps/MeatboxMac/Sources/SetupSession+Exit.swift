import Foundation

extension SetupSession {
    var inProgress: Bool {
        busy || (step != .launch && step != .complete)
    }

    func leave() {
        if step == .complete {
            step = .launch
        }
    }
}
