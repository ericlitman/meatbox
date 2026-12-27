import CryptoKit
import Foundation

public struct RemoteEnrollment: Decodable, Sendable {
    public struct Claim: Codable, Sendable {
        public let accountId: AccountId
        let publicKeyEd25519: String
        public let publicUrl: URL
        let installationId: String
        let proposalId: String
        let claimPublicKey: String
        let expiresAt: Int64

        var canonical: String {
            ["meatbox-bootstrap-v1", accountId.stringValue, publicKeyEd25519,
             publicUrl.absoluteString, installationId, proposalId, claimPublicKey,
             String(expiresAt)].joined(separator: "\n")
        }
    }

    public let claim: Claim
    let signature: String
    public let code: String
    public let service: String

    public static func publicKey(_ key: Data) throws -> String {
        try Curve25519.Signing.PrivateKey(rawRepresentation: key).publicKey.rawRepresentation
            .base64URL
    }

    public func validate(installation: String, key: Data, endpoint: URL) throws {
        let server = try Curve25519.Signing.PublicKey(
            rawRepresentation: Data(base64URL: claim.publicKeyEd25519)
        )
        guard claim.installationId == installation, claim.publicUrl == endpoint,
              endpoint.scheme == "https", try EndpointMigration.normalized(endpoint) == endpoint,
              try Self.publicKey(key) == claim.claimPublicKey,
              !claim.proposalId.contains("\n"),
              try server.isValidSignature(Data(base64URL: signature),
                                          for: Data(claim.canonical.utf8)),
              code == PairRequestCode.comparison(claim.canonical)
        else { throw PairingProblem.changed }
    }

    public func verify(
        installation: String, key: Data, endpoint: URL
    ) async throws -> ServerAccount {
        try validate(installation: installation, key: key, endpoint: endpoint)
        let probe = try HTTPInboxTransport(endpoint: endpoint)
        let account = try await probe.verifyIdentity()
        guard account.id == claim.accountId, account.key == claim.publicKeyEd25519
        else { throw PairingProblem.changed }
        return account
    }

    func owner(reusing staged: SyncedEnrollment?) throws -> (credential: String, token: String) {
        let credential = "cred_" + Data(SHA256.hash(data: Data(claim.canonical.utf8)).prefix(16))
            .base64URL
        if let staged, staged.credentialId == credential {
            return (credential, staged.token)
        }
        return try (credential, "mbx_owner_device_\(credential)." + Data.randomSecret(count: 32)
            .base64URL)
    }

    public func complete(
        installation: String, key: Data, endpoint: URL, enrollment: OwnerEnrollment,
        saved: [ServerAccount]
    ) async throws -> ServerAccount {
        let pinned = ServerAccount(id: claim.accountId, name: "", endpoint: endpoint,
                                   key: claim.publicKeyEd25519)
        guard try ServerDiscovery.matchesPins(pinned, saved: saved)
        else { throw PairingProblem.changed }
        let account = try await verify(installation: installation, key: key, endpoint: endpoint)
        do {
            if try await enrollment.resume(account) {
                return account
            }
        } catch InboxError.rejected(401, _) {}
        guard Double(claim.expiresAt) > Date().timeIntervalSince1970
        else { throw PairingProblem.expired }
        let staged = try enrollment.staged(account.id)
        let (credential, token) = try owner(reusing: staged)
        if staged?.token != token {
            try enrollment.stage(account, credentialId: credential, token: token)
        }
        let hash = SHA256.hash(data: Data(token.utf8)).hex
        let message = [claim.canonical, credential, hash].joined(separator: "\n")
        let signer = try Curve25519.Signing.PrivateKey(rawRepresentation: key)
        struct Proof: Encodable {
            let claim: Claim
            let credentialId: String
            let tokenHash: String
            let signature: String
        }
        let proof = try Proof(claim: claim, credentialId: credential, tokenHash: hash,
                              signature: signer.signature(for: Data(message.utf8)).base64URL)
        let client = try HTTPInboxTransport(endpoint: endpoint)
        let request = try await client.request("v1/bootstrap/claim", method: "POST",
                                               body: JSONEncoder().encode(proof),
                                               authenticated: false)
        do {
            _ = try await client.send(request)
        } catch is URLError { try Task.checkCancellation() }
        guard try await enrollment.resume(account) else { throw PairingProblem.save }
        return account
    }
}

#if os(macOS)
    public struct HostProviders: Sendable {
        public struct Runner: Sendable, Equatable {
            public let instance: String
            public let model: String
        }

        private static let disabledConstraint = JSONValue.string("Provider instance is disabled.")

        public let needsPublisher: Bool
        public let runner: Runner?

        public init(_ result: JSONValue) throws {
            guard result["runtimeMode"] == .string("full-access"),
                  case let .array(providers)? = result["providers"] else { throw T3Error.denied }
            let enabled = providers.filter(Self.isEnabled)
            func needsCLI(_ kind: String) -> Bool {
                kind == "muse" || kind == "pi"
            }
            needsPublisher = enabled.contains { needsCLI($0["driverKind"]?.string ?? "") }
            var candidates: [(kind: String, runner: Runner)] = []
            for provider in enabled {
                guard provider["canRunChildTask"] == .bool(true),
                      provider["constraints"] == .array([]),
                      let instance = provider["providerInstanceId"]?.string,
                      let kind = provider["driverKind"]?.string,
                      case let .array(models)? = provider["models"] else { continue }
                for model in models {
                    guard let id = model["id"]?.string, !id.isEmpty else { continue }
                    candidates.append((kind, Runner(instance: instance, model: id)))
                }
            }
            let claude = candidates
                .first { $0.kind == "claudeAgent" && $0.runner.model.hasPrefix("claude-") }
            let codex = candidates.first { $0.kind == "codex" && $0.runner.model.hasPrefix("gpt-") }
            let other = candidates.first {
                $0.kind != "claudeAgent" && $0.kind != "codex" && !needsCLI($0.kind)
                    && !$0.runner.model.hasPrefix("muse-")
            }
            let fallback = candidates.filter { needsCLI($0.kind) }
            let preferred = fallback.first { !$0.runner.model.hasPrefix("muse-wonder-") }
            runner = (claude ?? codex ?? other ?? preferred ?? fallback.first)?.runner
        }

        private static func isEnabled(_ provider: JSONValue) -> Bool {
            guard provider["enabled"] != .bool(false) else { return false }
            guard case let .array(constraints)? = provider["constraints"] else { return true }
            return !constraints.contains(disabledConstraint)
        }
    }
#endif
