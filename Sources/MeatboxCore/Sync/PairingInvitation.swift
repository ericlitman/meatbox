import Foundation

public enum PairingProblem: Error, Equatable {
    case invalid, used, expired, agent, changed, address, loopback, unreachable, limited
    case lost, stillConnected, save, denied

    public var message: String {
        switch self {
        case .invalid: "Check the link or code."
        case .used: "This link was already used."
        case .expired: "This link expired."
        case .agent: "This link is for an agent. Get a device link."
        case .changed: "The account or server changed. Get a new link."
        case .address: "Check the server address. Use HTTPS for a network server."
        case .loopback:
            "This link points to this iPhone. Get a link for the server’s network address."
        case .unreachable: "Couldn’t reach the server. Check the address and your connection."
        case .limited: "Too many attempts. Wait a minute and try again."
        case .denied: "The owner declined this request."
        case .lost: "Connection lost. The code may have been used. Get a fresh link."
        case .stillConnected: "Connection lost. Your saved account still works. Use a fresh link."
        case .save: "Couldn’t save this account. Check device storage and get a fresh link."
        }
    }

    public var retryable: Bool {
        self == .unreachable || self == .limited || self == .address
    }

    public static func failure(_ error: any Error, exchanging: Bool) -> Self {
        switch error {
        case let problem as Self: problem
        case InboxError.wrongAccount: .changed
        case InboxError.rejected(429, _): .limited
        case InboxError.rejected(_, "pairing_token_expired"): .expired
        case InboxError.rejected(_, "pairing_token_used"): .used
        case InboxError.rejected(400 ... 499, _): .invalid
        case is DecodingError: .changed
        default: exchanging ? .lost : .unreachable
        }
    }
}

public struct PairingInvitation: Sendable {
    public let endpoint: URL
    public let code: PairingCode

    public init(_ input: String, server: String? = nil, physicalPhone: Bool = false) throws {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let address: String
        if text.lowercased().hasPrefix("meatbox:") {
            guard let link = URLComponents(string: text, encodingInvalidCharacters: false),
                  link.host?.lowercased() == "pair", link.path.isEmpty,
                  link.user == nil, link.password == nil, link.port == nil,
                  link.fragment == nil, let items = link.queryItems, items.count == 2,
                  let url = items.first(where: { $0.name == "url" })?.value,
                  let token = items.first(where: { $0.name == "token" })?.value,
                  Self.isToken(token) else { throw PairingProblem.invalid }
            address = url
            code = .token(token)
        } else {
            let compact = text.filter { !$0.isWhitespace && $0 != "-" }
            let alphabet = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
            let valid = compact.allSatisfy(\.isASCII) && compact.uppercased().allSatisfy {
                alphabet.contains($0)
            }
            if compact.count == 8, valid {
                code = .shortCode(compact.uppercased())
            } else if Self.isToken(text) {
                code = .token(text)
            } else {
                throw PairingProblem.invalid
            }
            guard let server else { throw PairingProblem.address }
            address = server.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let url = URL(string: address, encodingInvalidCharacters: false),
              let normalized = try? EndpointMigration.normalized(url)
        else { throw PairingProblem.address }
        if physicalPhone, Self.isLoopback(normalized.host() ?? "") {
            throw PairingProblem.loopback
        }
        endpoint = normalized
    }

    private static func isLoopback(_ host: String) -> Bool {
        var address = in_addr()
        if inet_pton(AF_INET, host, &address) == 1 {
            return UInt32(bigEndian: address.s_addr) >> 24 == 127
        }
        return ["localhost", "[::1]", "::1"].contains(host)
    }

    private static func isToken(_ text: String) -> Bool {
        text.utf8.count == 43 && text.utf8.allSatisfy {
            (65 ... 90).contains($0) || (97 ... 122).contains($0)
                || (48 ... 57).contains($0) || $0 == 45 || $0 == 95
        }
    }

    public func inspect() async throws -> PairingOffer {
        try await withClient { try await $0.inspect(code) }
    }

    public func exchange(
        _ offer: PairingOffer, device: String, saved: HTTPInboxTransport? = nil
    ) async throws -> PairedAccount {
        try offer.validate(at: endpoint)
        let result: PairedAccount
        do {
            result = try await withClient { try await $0.exchange(code, deviceName: device) }
        } catch {
            try Task.checkCancellation()
            let failure = PairingProblem.failure(error, exchanging: true)
            guard failure == .lost, let saved, saved.accountId == offer.accountId,
                  await (try? EndpointMigration.normalized(saved.endpoint)) == endpoint,
                  let session = try? await saved.sessionInfo(),
                  session.publicKeyEd25519 == offer.publicKeyEd25519 else { throw failure }
            throw PairingProblem.stillConnected
        }
        try offer.validate(result)
        return result
    }

    private func withClient<T: Sendable>(
        _ operation: (HTTPInboxTransport) async throws -> T
    ) async throws -> T {
        let client = try HTTPInboxTransport(endpoint: endpoint)
        do {
            try Task.checkCancellation()
            let result = try await operation(client)
            await client.stop()
            try Task.checkCancellation()
            return result
        } catch {
            await client.stop()
            throw error
        }
    }
}

extension PairingOffer {
    func validate(at endpoint: URL) throws {
        guard manages, credentialKind == "owner_device" else { throw PairingProblem.agent }
        guard expiresAt.date > Date() else { throw PairingProblem.expired }
        guard (try? EndpointMigration.normalized(publicUrl)) == endpoint,
              (try? Data(base64URL: publicKeyEd25519).count) == 32
        else { throw PairingProblem.changed }
    }

    func validate(_ pair: PairedAccount) throws {
        guard pair.accountId == accountId, pair.publicKeyEd25519 == publicKeyEd25519,
              pair.credentialKind == credentialKind, pair.manages == manages, manages,
              pair.accountDisplayName == accountDisplayName, !pair.token.isEmpty,
              let endpoint = try? EndpointMigration.normalized(publicUrl),
              (try? EndpointMigration.normalized(pair.publicUrl)) == endpoint
        else { throw PairingProblem.changed }
    }
}
