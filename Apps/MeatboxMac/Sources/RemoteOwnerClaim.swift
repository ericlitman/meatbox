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

    private var legacy: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "Meatbox.RemoteClaim",
            kSecAttrAccount as String: installation,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrSynchronizable as String: false,
        ]
    }

    func key() throws -> Data {
        let accessible = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        var search = EnrollmentKeychain.scoped(legacy)
        search[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(search as CFDictionary, &result)
        if status == errSecSuccess, let data = result as? Data {
            return data
        }
        guard status == errSecItemNotFound else { throw PairingProblem.save }
        if let adopted = EnrollmentKeychain.adopt(legacy, accessible: accessible) {
            return adopted
        }
        let bytes = Curve25519.Signing.PrivateKey().rawRepresentation
        var item = EnrollmentKeychain.scoped(legacy)
        item[kSecAttrAccessible as String] = accessible
        item[kSecValueData as String] = bytes
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else {
            throw PairingProblem.save
        }
        return bytes
    }

    @MainActor func finish() {
        LinkedHostSetup.finishInstallation(on: host)
        SecItemDelete(EnrollmentKeychain.scoped(legacy) as CFDictionary)
        EnrollmentKeychain.evict(legacy)
    }
}

extension SetupSession {
    func prepare(_ host: LinkedHost) {
        guard !SetupFixtures.enabled else { return }
        run { [self] in
            remote = try await workspace.t3Integration.connected { client in
                let modes = try await client.call("orchestrator_capabilities",
                                                  ["environmentId": .string(host.id)])
                let provider = try HostProviders(modes).runnable.first
                try LinkedHostSetup.beginInstallation(on: host.id)
                let setup = LinkedHostSetup(host: host.id, purpose: "inspect", client: client)
                let receipt = try await setup.launch(SetupServerView.installer + " inspect",
                                                     output: LinkedHostSetup.schema([
                                                         "url": "string", "backend": "string",
                                                         "visibility": "string", "reuse": "boolean",
                                                     ]), provider: provider)
                return try await setup.wait(receipt) { value in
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
                "$HOME/.local/share/meatbox/bin/meatbox" setup server --version 0.1.0 \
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
            proposal.finish()
            remote = nil
            try await edit()
        }
    }
}
