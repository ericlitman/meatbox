import CryptoKit
import Foundation

public struct CreatedPairingOffer: Decodable, Sendable {
    public let pairingUri: URL
    public let shortCode: String
    public let expiresAt: Timestamp
}

public enum PublisherState: String, Decodable, Sendable {
    case absent, pending, enrolled
}

public struct PairRequest: Decodable, Sendable, Identifiable {
    public var id: String {
        requestId
    }

    public let requestId: String
    public let deviceName: String
    public let proposedCredentialId: String
    public let proposedTokenHash: String
    public let purpose: String?
    public let environmentId: String?
    public let expiresAt: Timestamp

    public func code(for account: ServerAccount) -> String {
        PairRequestCode.derive(requestId: requestId, account: account,
                               credentialId: proposedCredentialId, tokenHash: proposedTokenHash,
                               purpose: purpose, environment: environmentId)
    }
}

public enum PairRequestCode {
    static func derive(
        requestId: String, account: ServerAccount, credentialId: String, tokenHash: String,
        purpose: String? = nil, environment: String? = nil
    ) -> String {
        var message = ["meatbox-pair-request-v1", requestId, account.id.stringValue,
                       account.key, account.endpoint.absoluteString, credentialId, tokenHash]
            .joined(separator: "\n")
        if let purpose, let environment {
            message += "\n\(purpose)\n\(environment)"
        }
        return comparison(message)
    }

    static func comparison(_ message: String) -> String {
        let bits = SHA256.hash(data: Data(message.utf8)).prefix(5)
            .reduce(UInt64.zero) { $0 << 8 | UInt64($1) }
        let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
        return String((0 ..< 8).reversed().map { alphabet[Int(bits >> ($0 * 5) & 31)] })
    }

    public static func display(_ code: String) -> String {
        "\(code.prefix(4))-\(code.suffix(4))"
    }
}

struct IssuedOwner: Decodable {
    let credentialId: String
    let token: String
}

struct CreatedRequest: Decodable {
    let requestId: String
    let expiresAt: Timestamp
}

private struct OwnerGrant: Encodable {
    let credentialKind = "owner_device"
    let label: String
    let allowedOperations = ["*"]
    let allowAllProjects = true
    let allowedProjectIds: [String] = []
    var includeShortCode: Bool?
    var ttlSeconds: Int?
}

public extension HTTPInboxTransport {
    func inspect(_ code: PairingCode) async throws -> PairingOffer {
        let offer: PairingOffer = try await read(request("v1/pair/inspect", method: "POST",
                                                         body: JSONEncoder().encode(code.fields),
                                                         authenticated: false))
        try offer.validate(at: endpoint)
        return offer
    }

    func exchange(
        _ code: PairingCode,
        deviceName: String,
        deviceId: DeviceId? = nil
    ) async throws -> PairedAccount {
        var fields = code.fields
        fields["deviceName"] = deviceName
        fields["deviceId"] = deviceId?.stringValue
        return try await read(request("v1/pair/exchange", method: "POST",
                                      body: JSONEncoder().encode(fields), authenticated: false))
    }

    func createPairingOffer() async throws -> CreatedPairingOffer {
        _ = try await sessionInfo()
        let grant = OwnerGrant(label: "Meatbox device", includeShortCode: true, ttlSeconds: 300)
        let call = try await request(
            "v1/pair/offers",
            method: "POST",
            body: JSONEncoder().encode(grant)
        )
        let (data, _) = try await send(call, accepting: [201])
        return try JSONDecoder().decode(CreatedPairingOffer.self, from: data)
    }

    internal func createOwnerCredential(label: String) async throws -> IssuedOwner {
        let call = try await request("v1/credentials", method: "POST",
                                     body: JSONEncoder().encode(OwnerGrant(label: label)))
        let (data, _) = try await send(call, accepting: [201])
        return try JSONDecoder().decode(IssuedOwner.self, from: data)
    }

    internal func createPairingRequest(
        device: String, credentialId: String, tokenHash: String, pollHash: String
    ) async throws -> CreatedRequest {
        let fields = ["deviceName": device, "proposedCredentialId": credentialId,
                      "proposedTokenHash": tokenHash, "pollSecretHash": pollHash]
        let call = try await request("v1/pair/requests", method: "POST",
                                     body: JSONEncoder().encode(fields), authenticated: false)
        let (data, _) = try await send(call, accepting: [201])
        return try JSONDecoder().decode(CreatedRequest.self, from: data)
    }

    func listPairingRequests() async throws -> [PairRequest] {
        struct List: Decodable {
            let requests: [PairRequest]
        }
        let call = try await request("v1/pair/requests", query: [
            URLQueryItem(name: "waitSeconds", value: "30"),
        ])
        let (data, _) = try await send(call)
        return try JSONDecoder().decode(List.self, from: data).requests
    }

    func publisherState(on environment: String, waiting: Bool) async throws -> PublisherState? {
        struct List: Decodable {
            let publisher: PublisherState?
        }
        var query = [URLQueryItem(name: "publisherEnvironmentId", value: environment)]
        if waiting {
            query.append(URLQueryItem(name: "waitSeconds", value: "30"))
        }
        let list: List = try await read(request("v1/pair/requests", query: query))
        return list.publisher
    }

    func decidePairingRequest(
        _ pending: PairRequest, account: ServerAccount, approve: Bool, projects: [String]? = nil
    ) async throws {
        struct Decision: Encodable {
            let approve: Bool
            let code: String
            let approvedProjectIds: [String]?
        }
        _ = try await verifyIdentity(account)
        let body = try JSONEncoder().encode(Decision(approve: approve,
                                                     code: pending.code(for: account),
                                                     approvedProjectIds: projects))
        _ = try await send(request("v1/pair/requests/\(pending.id)/decision", method: "POST",
                                   body: body))
    }

    internal func pollPairingRequest(
        _ id: String, secret: String, token: String? = nil
    ) async throws -> String {
        struct Poll: Encodable {
            let pollSecret: String
            let proposedToken: String?
            let waitSeconds = 30
        }
        let body = try JSONEncoder().encode(Poll(pollSecret: secret, proposedToken: token))
        let call = try await request("v1/pair/requests/\(id)/status", method: "POST", body: body,
                                     authenticated: false)
        let (data, _) = try await send(call)
        return try JSONDecoder().decode([String: String].self, from: data)["status"] ?? ""
    }
}
