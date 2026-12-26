import CryptoKit
import Foundation
import MeatboxCore
import Security

struct RemoteOwnerClaim {
    let host: String
    let thread: String
    let installation: String
    let endpoint: URL
    var enrollment: RemoteEnrollment?

    private var query: [String: Any] {
        EnrollmentKeychain.query(.remoteClaim, account: installation)
    }

    func key() throws -> Data {
        try EnrollmentKeychain.withLock {
            var search = query
            search[kSecReturnData as String] = true
            var result: CFTypeRef?
            let status = SecItemCopyMatching(search as CFDictionary, &result)
            if status == errSecSuccess, let data = result as? Data {
                return data
            }
            guard status == errSecItemNotFound else { throw PairingProblem.save }
            if let adopted = try EnrollmentKeychain.adopt(.remoteClaim, account: installation) {
                return adopted
            }
            let bytes = Curve25519.Signing.PrivateKey().rawRepresentation
            var item = query
            item[kSecAttrAccessible as String] = EnrollmentKeychain.Service.remoteClaim.accessible
            item[kSecValueData as String] = bytes
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else {
                throw PairingProblem.save
            }
            return bytes
        }
    }

    @MainActor func finish() throws {
        LinkedHostSetup.finishInstallation(on: host)
        try EnrollmentKeychain.withLock {
            let status = SecItemDelete(query as CFDictionary)
            guard [errSecSuccess, errSecItemNotFound].contains(status) else {
                throw PairingProblem.save
            }
            try EnrollmentKeychain.evict(.remoteClaim, account: installation)
        }
    }
}

extension SetupSession {
    func prepare(_ host: LinkedHost) {
        guard !SetupFixtures.enabled else { return }
        run { [self] in
            remote = try await workspace.t3Integration.connected { client in
                let modes = try await client.call("orchestrator_capabilities",
                                                  ["environmentId": .string(host.id)])
                let runner = try HostProviders(modes).runner
                try LinkedHostSetup.beginInstallation(on: host.id)
                let setup = LinkedHostSetup(host: host.id, purpose: "inspect", client: client)
                let inspect = LinkedHostSetup.binary + " setup inspect"
                let command = CLIRelease.current?.installCommand(then: inspect) ?? inspect
                let fields = [
                    "url": "string", "backend": "string", "visibility": "string",
                    "reuse": "boolean", "outcome": "string", "release": "string",
                    "accountId": "string",
                ]
                let schema = LinkedHostSetup.schema(fields, optional: Set(fields.keys))
                let receipt = try await setup.launch(command, output: schema, runner: runner)
                return try await setup.wait(receipt) { value in
                    guard value["outcome"] != .string("unmanaged") else {
                        throw T3Error.programInUse
                    }
                    guard let thread = receipt.thread, let raw = value["url"]?.string,
                          let url = URL(string: raw), url.scheme == "https", url.host != nil,
                          value["backend"] == .string("http://127.0.0.1:7420"),
                          value["visibility"] == .string("tailnet only")
                    else { throw T3Error.invalidResponse }
                    return RemoteOwnerClaim(host: host.id, thread: thread,
                                            installation: receipt.request, endpoint: url)
                }
            }
        }
    }

    func approve(_ proposal: RemoteOwnerClaim) {
        run { [self] in
            let key = try proposal.key()
            let publicKey = try RemoteEnrollment.publicKey(key)
            let claim = try await workspace.t3Integration.connected { client in
                let setup = LinkedHostSetup(host: proposal.host, purpose: "server", client: client)
                let command = """
                \(LinkedHostSetup.binary) setup server \
                --approve \(LinkedHostSetup.quote(proposal.endpoint.absoluteString)) \
                --installation-id \(proposal.installation) --claim-key=\(publicKey)
                """
                let receipt = try await setup.launch(command, output: LinkedHostSetup.schema([
                    "code": "string", "signature": "string", "service": "string",
                ], claim: true), thread: proposal.thread)
                return try await setup.wait(receipt) { output in
                    let enrollment = try JSONDecoder().decode(RemoteEnrollment.self,
                                                              from: JSONEncoder().encode(output))
                    try enrollment.validate(installation: proposal.installation, key: key,
                                            endpoint: proposal.endpoint)
                    return enrollment
                }
            }
            _ = try await claim.verify(installation: proposal.installation, key: key,
                                       endpoint: proposal.endpoint)
            RemoteServerHosts[claim.claim.accountId] = proposal.host
            var verified = proposal
            verified.enrollment = claim
            remote = verified
        }
    }

    func claim(_ proposal: RemoteOwnerClaim) {
        guard let claim = proposal.enrollment else { return }
        run { [self] in
            let account: ServerAccount
            do {
                account = try await claim.complete(
                    installation: proposal.installation, key: proposal.key(),
                    endpoint: proposal.endpoint, enrollment: workspace.enrollment,
                    saved: workspace.accounts
                )
            } catch PairingProblem.expired {
                try await workspace.t3Integration.connected { client in
                    let setup = LinkedHostSetup(
                        host: proposal.host,
                        purpose: "server",
                        client: client
                    )
                    try setup.retry(in: proposal.thread)
                }
                remote?.enrollment = nil
                throw PairingProblem.expired
            }
            try await workspace.activate(account, setupOwned: true)
            remote = nil
            try proposal.finish()
            try await continueSetup(.connect)
        }
    }
}
