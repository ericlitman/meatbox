import Foundation

public enum MeatboxRuntime {
    public static let appName = "Meatbox"
    public static let schemaVersion = 1
    public static let defaultEndpoint = "http://127.0.0.1:7420"

    public static func endpointURL(_ address: String) -> URL? {
        guard let parts = URLComponents(string: address, encodingInvalidCharacters: false),
              parts.scheme == "http" || parts.scheme == "https",
              let host = parts.host, !host.isEmpty,
              parts.port.map({ (1 ... 65535).contains($0) }) ?? true,
              parts.user == nil, parts.password == nil,
              parts.path.isEmpty || parts.path == "/",
              parts.query == nil, parts.fragment == nil
        else { return nil }

        return parts.url
    }
}
