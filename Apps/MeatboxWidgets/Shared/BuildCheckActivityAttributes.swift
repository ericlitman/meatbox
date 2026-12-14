import ActivityKit
import Foundation

struct BuildCheckActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        let checked: Int
        let total: Int

        var progress: String {
            "\(checked)/\(total)"
        }
    }

    let accountId: String
    let requestId: String
    let identity: String
    let build: String?
    let url: URL?

    var title: String {
        build.map { "Build \($0)" } ?? "Build check"
    }
}
