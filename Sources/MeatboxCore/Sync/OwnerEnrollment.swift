import CryptoKit
import Foundation

public struct OwnerEnrollment: Sendable {
    private let root: URL
    private let credentials: KeychainCredentialStore
    private let pending: KeychainCredentialStore

    public init(root: URL) {
        self.root = root
        credentials = KeychainCredentialStore(root: root)
        pending = KeychainCredentialStore(root: root, pending: true)
    }

    public func hasPending(_ id: AccountId) throws -> Bool {
        try pending.token(for: id) != nil
    }

    public func stage(_ account: ServerAccount, credentialId: String, token: String) throws {
        let record = SyncedEnrollment(account: account, credentialId: credentialId, token: token,
                                      migrationSeq: 0)
        let data = try JSONEncoder().encode(record).base64EncodedString()
        try pending.setToken(data, for: account.id)
        guard try pending.token(for: account.id) == data else { throw PairingProblem.save }
    }

    func staged(_ id: AccountId) throws -> SyncedEnrollment? {
        guard let value = try pending.token(for: id),
              let data = Data(base64Encoded: value) else { return nil }
        return try JSONDecoder().decode(SyncedEnrollment.self, from: data)
    }

    public func resume(_ account: ServerAccount) async throws -> Bool {
        guard !SyncedEnrollmentStore.dismissed(account.id),
              let record = try staged(account.id) else { return false }
        guard record.account.key == account.key, record.account.id == account.id,
              record.account.endpoint == account.endpoint else { throw PairingProblem.changed }
        try await authorize(account, credentialId: record.credentialId, token: record.token)
        return true
    }

    private func verified(
        _ record: SyncedEnrollment
    ) async throws -> (client: HTTPInboxTransport, record: SyncedEnrollment) {
        let account = record.account
        let memory = InMemoryCredentialStore()
        memory.setToken(record.token, for: account.id)
        let client = try HTTPInboxTransport(
            endpoint: account.endpoint, account: AccountDirectory(
                root: root,
                accountId: account.id
            ),
            publicKeyEd25519: account.key, credentials: memory, migrationSeq: record.migrationSeq
        )
        let session = try await client.sessionInfo()
        guard session.credentialId == record.credentialId else { throw PairingProblem.changed }
        let current = await ServerAccount(id: account.id, name: account.name,
                                          endpoint: client.endpoint, key: account.key)
        return await (client, SyncedEnrollment(account: current, credentialId: record.credentialId,
                                               token: record.token,
                                               migrationSeq: client.migrationSeq))
    }

    public func authorize(
        _ account: ServerAccount, credentialId: String, token: String, migrationSeq: UInt64 = 0
    ) async throws {
        let directory = AccountDirectory(root: root, accountId: account.id)
        let existing = try HTTPInboxTransport(endpoint: account.endpoint, account: directory,
                                              publicKeyEd25519: account.key,
                                              credentials: credentials)
        let sequence = await max(migrationSeq, existing.migrationSeq)
        await existing.stop()
        let record = SyncedEnrollment(account: account, credentialId: credentialId,
                                      token: token, migrationSeq: sequence)
        let (client, current) = try await verified(record)
        await client.stop()
        try Task.checkCancellation()
        try HTTPInboxTransport.authorize(
            token, at: current.account.endpoint, key: account.key,
            account: directory,
            credentials: credentials, migrationSeq: current.migrationSeq
        )
        SyncedEnrollmentStore.dismiss(account.id, removed: false)
        _ = try? SyncedEnrollmentStore.export(current)
    }

    public func finish(_ account: AccountId) {
        try? pending.setToken(nil, for: account)
    }

    private func reusable(_ account: ServerAccount) throws -> SyncedEnrollment? {
        let prefix = "mbx_owner_device_"
        guard !SyncedEnrollmentStore.dismissed(account.id),
              let token = try credentials.token(for: account.id), token.hasPrefix(prefix),
              let credentialId = token.dropFirst(prefix.count).split(separator: ".").first
        else { return nil }
        let synced = try SyncedEnrollmentStore.records().first {
            $0.account.id == account.id && $0.account.key == account.key
        }
        let directory = AccountDirectory(root: root, accountId: account.id)
        guard try synced != nil || HTTPInboxTransport.isAuthorized(
            token, key: account.key, account: directory
        ) else { return nil }
        return SyncedEnrollment(account: account, credentialId: String(credentialId),
                                token: token, migrationSeq: synced?.migrationSeq ?? 0)
    }

    private func reuse(_ account: ServerAccount) async throws -> ServerAccount? {
        guard let saved = try reusable(account) else { return nil }
        do {
            try await authorize(account, credentialId: saved.credentialId, token: saved.token,
                                migrationSeq: saved.migrationSeq)
            return account
        } catch InboxError.rejected(401, _) {
            return nil
        }
    }

    public func signIn(
        _ account: ServerAccount, among candidates: [ServerCandidate], device: String
    ) async throws -> ServerAccount? {
        let matching = candidates.filter { $0.account == account }
        if let owner = try await automatic(matching, device: device) {
            return owner
        }
        return try await reuse(account)
    }

    public func automatic(
        _ candidates: [ServerCandidate], device: String
    ) async throws -> ServerAccount? {
        let eligible = try candidates.filter {
            guard !$0.pinConflict else { return false }
            return try $0.enrollment != nil || pending.token(for: $0.account.id) != nil
                || reusable($0.account) != nil
        }
        guard eligible.count == 1, let candidate = eligible.first else { return nil }
        let account = candidate.account
        do {
            if try await resume(account) {
                return account
            }
        } catch InboxError.rejected(401, _) {
            finish(account.id)
        }
        if let reused = try await reuse(account) {
            return reused
        }
        guard let record = candidate.enrollment else { return nil }
        let (owner, _) = try await verified(record)
        let issued = try await owner.createOwnerCredential(label: device)
        await owner.stop()
        guard issued.credentialId != record.credentialId else { throw PairingProblem.changed }
        try await authorize(account, credentialId: issued.credentialId, token: issued.token,
                            migrationSeq: record.migrationSeq)
        return account
    }

    public func export(
        _ transport: HTTPInboxTransport
    ) async throws -> (account: ServerAccount, synchronized: Bool) {
        let session = try await transport.sessionInfo()
        let account = try await transport.verifyIdentity()
        guard let token = try credentials.token(for: account.id),
              token.hasPrefix("mbx_owner_device_\(session.credentialId).")
        else { throw PairingProblem.changed }
        let record = await SyncedEnrollment(account: account, credentialId: session.credentialId,
                                            token: token, migrationSeq: transport.migrationSeq)
        return (account, (try? SyncedEnrollmentStore.export(record)) == true)
    }

    public func requestApproval(
        _ account: ServerAccount, device: String,
        display: @MainActor @Sendable (String) -> Void
    ) async throws {
        let client = try HTTPInboxTransport(endpoint: account.endpoint)
        _ = try await client.verifyIdentity(account)
        let credential = try "cred_" + Data.randomSecret(count: 16).base64URL
        let token = try "mbx_owner_device_\(credential)." + Data.randomSecret(count: 32).base64URL
        let secret = try Data.randomSecret(count: 32).base64URL
        let hash = SHA256.hash(data: Data(token.utf8)).hex
        let request = try await client.createPairingRequest(
            device: device, credentialId: credential, tokenHash: hash,
            pollHash: SHA256.hash(data: Data(secret.utf8)).hex
        )
        let code = PairRequestCode.derive(requestId: request.requestId, account: account,
                                          credentialId: credential, tokenHash: hash)
        await display(PairRequestCode.display(code))
        while !Task.isCancelled {
            let status = try await client.pollPairingRequest(request.requestId, secret: secret)
            if status == "pending" {
                continue
            }
            guard status == "approved" else { throw PairingProblem.denied }
            _ = try await client.verifyIdentity(account)
            try stage(account, credentialId: credential, token: token)
            do {
                let result = try await client.pollPairingRequest(request.requestId, secret: secret,
                                                                 token: token)
                guard result == "completed" else { throw PairingProblem.changed }
            } catch is URLError {
                try Task.checkCancellation()
            }
            try await authorize(account, credentialId: credential, token: token)
            return
        }
        throw CancellationError()
    }
}
