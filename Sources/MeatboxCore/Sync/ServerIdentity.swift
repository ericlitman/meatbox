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
            try await follow(header, from: (origin, migrationSeq))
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

public extension HTTPInboxTransport {
    func migrate(to proposed: URL) async throws -> ServerAccount {
        let current = try await verifyIdentity()
        let session = try await sessionInfo()
        let target = try EndpointMigration.normalized(proposed)
        guard let sequence = session.migrationSeq,
              current.endpoint == session.publicUrl else { throw PairingProblem.changed }
        if current.endpoint != target {
            let probe = try HTTPInboxTransport(endpoint: target)
            try await probe.preflight(current)
            try await destinationSession(at: target, current)
            struct Move: Encodable {
                let expectedPublicUrl: URL
                let migrationSeq: UInt64
                let toEndpoint: URL
                let ttlSeconds = 86400
            }
            struct Receipt: Decodable {
                let signedHeaderValue: String
            }
            let body = try JSONEncoder().encode(Move(expectedPublicUrl: current.endpoint,
                                                     migrationSeq: sequence, toEndpoint: target))
            guard endpoint == current.endpoint else { throw PairingProblem.changed }
            let call = try await request("v1/endpoint-migration", method: "POST", body: body)
            let (data, _) = try await send(call, accepting: [200, 201])
            let receipt = try JSONDecoder().decode(Receipt.self, from: data)
            if endpoint != target {
                try await follow(receipt.signedHeaderValue, from: (current.endpoint, sequence))
            }
        }
        let verified = try await verifyIdentity(current)
        guard verified.endpoint == target, try await sessionInfo().publicUrl == target
        else { throw PairingProblem.changed }
        return verified
    }

    private func destinationSession(at target: URL, _ current: ServerAccount) async throws {
        var call = try await request("v1/session")
        call.url = target.appending(path: "v1/session")
        let session: AccountSession = try await read(call)
        guard session.accountId == current.id, session.publicKeyEd25519 == current.key,
              session.publicUrl == current.endpoint else { throw PairingProblem.changed }
    }

    private func preflight(_ current: ServerAccount) async throws {
        let nonce = try Data.randomSecret(count: 32).base64URL
        let call = try await request("v1/identity", method: "POST",
                                     body: JSONEncoder().encode(["challenge": nonce]),
                                     authenticated: false)
        let reply: ServerIdentity = try await read(call)
        let identity = try reply.verify(nonce, at: current.endpoint)
        guard identity.id == current.id, identity.key == current.key
        else { throw PairingProblem.changed }
    }
}
