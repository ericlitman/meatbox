import Foundation

extension SetupSession {
    var inProgress: Bool {
        busy || (step != .launch && step != .complete)
    }

    func leave() {
        if step == .complete {
            reset()
        } else if step == .deviceApproval, workspace.joining, workspace.store != nil {
            back()
        }
    }
}
