import CryptoKit
import Foundation

public struct ServerAccount: Codable, Identifiable, Sendable, Hashable {
    public let id: AccountId
    public let name: String
    public let endpoint: URL
    public let key: String

    public init(id: AccountId, name: String, endpoint: URL, key: String) {
        self.id = id
        self.name = name
        self.endpoint = endpoint
        self.key = key
    }
}

struct ServerIdentity: Decodable {
    let accountId: AccountId
    let accountDisplayName: String
    let publicUrl: URL
    let publicKeyEd25519: String
    let challenge: String
    let signature: String

    func verify(_ nonce: String, at endpoint: URL) throws -> ServerAccount {
        let url = try EndpointMigration.normalized(publicUrl)
        let message = ["meatbox-identity-v1", accountId.stringValue, publicKeyEd25519,
                       url.absoluteString, challenge].joined(separator: "\n")
        let key = try Curve25519.Signing.PublicKey(
            rawRepresentation: Data(base64URL: publicKeyEd25519)
        )
        guard challenge == nonce, try Data(base64URL: nonce).count == 32,
              publicUrl == url, url == endpoint,
              try key.isValidSignature(Data(base64URL: signature), for: Data(message.utf8))
        else { throw PairingProblem.changed }
        return ServerAccount(id: accountId, name: accountDisplayName, endpoint: url,
                             key: publicKeyEd25519)
    }
}

extension Data {
    static func randomSecret(count: Int) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        guard SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess
        else { throw PairingProblem.save }
        return Data(bytes)
    }
}

public extension HTTPInboxTransport {
    func verifyIdentity(_ expected: ServerAccount? = nil) async throws -> ServerAccount {
        let nonce = try Data.randomSecret(count: 32).base64URL
        let origin = endpoint
        let call = try await request("v1/identity", method: "POST",
                                     body: JSONEncoder().encode(["challenge": nonce]),
                                     authenticated: false)
        let (data, http) = try await send(call)
        let reply = try JSONDecoder().decode(ServerIdentity.self, from: data)
        guard origin == endpoint else { throw PairingProblem.changed }
        let header = http.value(forHTTPHeaderField: "X-Meatbox-Endpoint-Moved")
        if account != nil, let header, (try? reply.verify(nonce, at: origin)) == nil {
            try follow(header, from: (origin, migrationSeq))
            return try await verifyIdentity(expected)
        }
        let identity = try reply.verify(nonce, at: origin)
        guard expected.map({ $0.id == identity.id && $0.key == identity.key }) ?? true
        else { throw PairingProblem.changed }
        if let account {
            guard identity.id == account.accountId, identity.key == key?.base64URL
            else { throw InboxError.wrongAccount }
        }
        return identity
    }
}
