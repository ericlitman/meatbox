import Foundation

public enum MeatboxRuntime {
    public static let appName = "Meatbox"
    public static let schemaVersion = 1
    public static let defaultEndpoint = "http://127.0.0.1:7420"

    public struct LocalHealth: Decodable, Equatable, Sendable {
        public let app: String
        public let schemaVersion: Int
        public let endpoint: String
    }

    public static func fetchHealth(timeout: TimeInterval = 5) async throws -> LocalHealth {
        let url = URL(string: "\(defaultEndpoint)/health")!
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(LocalHealth.self, from: data)
    }
}
