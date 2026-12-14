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

    var title: String {
        build.map { "Build \($0)" } ?? "Build check"
    }

    var url: URL? {
        var components = URLComponents()
        components.scheme = "meatbox"
        components.host = "request"
        guard let path = requestId.addingPercentEncoding(withAllowedCharacters: .alphanumerics)
        else { return nil }
        components.percentEncodedPath = "/" + path
        components.queryItems = [URLQueryItem(name: "tab", value: "device-check")]
        return components.url
    }
}
