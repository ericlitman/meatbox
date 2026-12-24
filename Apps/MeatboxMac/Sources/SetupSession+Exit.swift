import Foundation

struct LinkedHost: Identifiable {
    enum System: String {
        case mac = "macOS"
        case linux = "Linux"
    }

    let id: String
    let name: String
    let system: System?
}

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
