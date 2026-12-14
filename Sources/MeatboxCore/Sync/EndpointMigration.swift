import CryptoKit
import Foundation

extension Timestamp {
    var date: Date {
        Date(timeIntervalSince1970: Double(unixSeconds) + Double(nanoseconds) / 1_000_000_000)
    }

    static func instant(_ date: Date) throws -> Timestamp {
        try Timestamp(date.ISO8601Format(.init(includingFractionalSeconds: true)))
    }
}

extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    init(base64URL text: String) throws {
        let padded = text.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
            + String(repeating: "=", count: (4 - text.utf8.count % 4) % 4)
        guard let bytes = Data(base64Encoded: padded), bytes.base64URL == text else {
            throw ContractError.invalid("base64url")
        }
        self = bytes
    }
}

public struct EndpointMigration: Codable, Sendable {
    public let accountId: AccountId
    public let fromEndpoint: String
    public let toEndpoint: String
    public let issuedAt: String
    public let expiresAt: String
    public let seq: UInt64

    static func normalized(_ url: URL) throws -> URL {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil
        else { throw URLError(.badURL) }
        parts.scheme = scheme
        parts.host = host
        if parts.port == (scheme == "https" ? 443 : 80) {
            parts.port = nil
        }
        while parts.path.hasSuffix("/") {
            parts.path.removeLast()
        }
        guard let result = parts.url else { throw URLError(.badURL) }
        return result
    }

    public static func verify(
        _ header: String,
        publicKey: Data,
        account: AccountId,
        current: (url: URL, sequence: UInt64),
        now: Date
    ) throws -> Self {
        let parts = header.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2 else { throw ContractError.invalid("migration header") }
        let bytes = try Data(base64URL: String(parts[0]))
        let signature = try Data(base64URL: String(parts[1]))
        let key = try Curve25519.Signing.PublicKey(rawRepresentation: publicKey)
        let message = Data("meatbox-endpoint-migration-v1\n".utf8) + bytes
        guard key.isValidSignature(signature, for: message) else {
            throw ContractError.invalid("migration signature")
        }
        let move = try JSONDecoder().decode(Self.self, from: bytes)
        let canonical = try JSONValue(encoding: move).canonicalJSON()
        let source = try normalized(current.url)
        guard bytes.elementsEqual(canonical.utf8), move.accountId == account,
              move.fromEndpoint == source.absoluteString, move.seq > current.sequence,
              try Timestamp(move.issuedAt).date <= now.addingTimeInterval(300),
              try Timestamp(move.expiresAt).date > now,
              let url = URL(string: move.toEndpoint, encodingInvalidCharacters: false)
        else { throw ContractError.invalid("migration") }
        let target = try normalized(url)
        let loopback = ["localhost", "127.0.0.1", "[::1]", "::1"].contains(target.host() ?? "")
        if source.scheme == "https", target.scheme == "http", !loopback {
            throw ContractError.invalid("insecure migration")
        }
        return move
    }
}
