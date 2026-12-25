import AppKit
import MeatboxCore
import Network
import Security

protocol T3GrantStore {
    func read(_ server: T3Server) throws -> T3Grant?
    func write(_ grant: T3Grant?, for server: T3Server) throws
    func delivery(_ grant: T3Grant?, server: T3Server, account: AccountId) throws
}

struct T3Keychain: T3GrantStore {
    private let deliveryService = "Meatbox T3 delivery"

    private func grantAccount(_ server: T3Server) -> String {
        server.environmentId + " " + server.issuer
    }

    func read(_ server: T3Server) throws -> T3Grant? {
        let data: Data? = try EnrollmentKeychain.withLock {
            var attributes = EnrollmentKeychain.query(.t3OAuth, account: grantAccount(server))
            attributes[kSecReturnData as String] = true
            var result: CFTypeRef?
            let status = SecItemCopyMatching(attributes as CFDictionary, &result)
            if status == errSecItemNotFound {
                return try EnrollmentKeychain.adopt(.t3OAuth, account: grantAccount(server))
            }
            guard status == errSecSuccess, let data = result as? Data else {
                throw PairingProblem.save
            }
            return data
        }
        return try data.map { try JSONDecoder().decode(T3Grant.self, from: $0) }
    }

    func write(_ grant: T3Grant?, for server: T3Server) throws {
        let data = try grant.map { try JSONEncoder().encode($0) }
        try EnrollmentKeychain.withLock {
            try save(data, query: EnrollmentKeychain.query(.t3OAuth, account: grantAccount(server)))
            try EnrollmentKeychain.evict(.t3OAuth, account: grantAccount(server))
        }
    }

    func delivery(_ grant: T3Grant?, server: T3Server, account: AccountId) throws {
        if grant == nil {
            try deleteLoginGrant(account)
        }
        guard let group = Bundle.main.object(
            forInfoDictionaryKey: "T3DeliveryAccessGroup"
        ) as? String, group.hasSuffix(".com.meatbox.t3-delivery") else {
            if grant == nil {
                return
            }
            throw T3Error.denied
        }
        let attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: deliveryService,
            kSecAttrAccount as String: account.stringValue,
            kSecAttrAccessGroup as String: group,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrSynchronizable as String: false,
        ]
        try save(grant?.deliveryData(for: server), query: attributes)
    }

    private func deleteLoginGrant(_ account: AccountId) throws {
        let itemNotFound: Int32 = 44
        let task = Process()
        task.executableURL = URL(filePath: "/usr/bin/security")
        task.arguments = ["delete-generic-password", "-s", deliveryService,
                          "-a", account.stringValue]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try task.run()
        task.waitUntilExit()
        guard [0, itemNotFound].contains(task.terminationStatus) else {
            throw PairingProblem.save
        }
    }

    private func save(_ data: Data?, query: [String: Any]) throws {
        var attributes = query
        guard let data else {
            let status = SecItemDelete(attributes as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound
            else { throw PairingProblem.save }
            return
        }
        let changes = [kSecValueData as String: data]
        let status = SecItemUpdate(attributes as CFDictionary, changes as CFDictionary)
        if status == errSecSuccess {
            return
        }
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        attributes.merge(changes) { _, new in new }
        guard
            status == errSecItemNotFound,
            SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess
        else { throw PairingProblem.save }
    }
}

enum T3Browser {
    @MainActor private static func copyPairingCode(_ server: T3Server) async throws -> Int {
        let issued = try await T3Discovery.command([
            "auth", "pairing", "create", "--ttl", "2m", "--json", "--label", "Meatbox",
            "--scope", "orchestration:read", "--scope", "orchestration:operate",
            "--scope", "settings:write", "--scope", "source-control:write",
        ], home: server.home)
        try Task.checkCancellation()
        guard let credential = issued["credential"]?.string, !credential.isEmpty,
              let raw = issued["expiresAt"]?.string,
              let expires = try? Timestamp(raw).date, expires > Date()
        else { throw T3Error.invalidResponse }
        let board = NSPasteboard.general
        board.prepareForNewContents(with: .currentHostOnly)
        guard board.setString(credential, forType: .string) else { throw T3Error.invalidResponse }
        let change = board.changeCount
        Task {
            try? await Task.sleep(for: .seconds(max(0, expires.timeIntervalSinceNow)))
            clear(change)
        }
        return change
    }

    @MainActor private static func clear(_ change: Int) {
        if NSPasteboard.general.changeCount == change {
            NSPasteboard.general.clearContents()
        }
    }

    @MainActor static func authorize(
        _ server: T3Server, copyCode: Bool,
        open: @escaping @MainActor @Sendable (URL) -> Bool = { NSWorkspace.shared.open($0) }
    ) async throws -> T3Grant {
        guard T3Server.loopback(server.endpoint) else { throw T3Error.denied }
        let change = copyCode ? try await copyPairingCode(server) : nil
        defer {
            if let change {
                clear(change)
            }
        }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let (ports, ready) = AsyncThrowingStream<UInt16, Error>.makeStream()
        let (requests, incoming) = AsyncThrowingStream<NWConnection, Error>.makeStream()
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                if let port = listener.port {
                    ready.yield(port.rawValue)
                }
            case let .failed(error):
                ready.finish(throwing: error)
                incoming.finish(throwing: error)
            default: break
            }
        }
        listener.newConnectionHandler = { incoming.yield($0) }
        listener.start(queue: .global())
        defer { listener.cancel() }
        var iterator = ports.makeAsyncIterator()
        guard
            let port = try await iterator.next(),
            let redirect = URL(string: "http://127.0.0.1:\(port)/callback")
        else { throw T3Error.unreachable }
        return try await T3Authorization.authorize(server, redirect: redirect) { url in
            try Task.checkCancellation()
            guard await open(url) else {
                throw T3Error.unreachable
            }
            for try await connection in requests {
                connection.start(queue: .global())
                if let callback = try await callback(connection, redirect: redirect) {
                    return callback
                }
            }
            throw T3Error.unreachable
        }
    }

    private static func callback(_ connection: NWConnection, redirect: URL) async throws -> URL? {
        defer { connection.cancel() }
        var data = Data()
        while !data.contains(10) {
            let chunk: Data = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    connection
                        .receive(
                            minimumIncompleteLength: 1,
                            maximumLength: 65536
                        ) { bytes, _, _, error in
                            if let bytes {
                                continuation.resume(returning: bytes)
                            } else {
                                continuation.resume(throwing: error ?? NWError.posix(.ECONNRESET))
                            }
                        }
                }
            } onCancel: {
                connection.cancel()
            }
            data.append(chunk)
        }
        guard let line = String(data: data.prefix(while: { $0 != 10 }), encoding: .utf8)
        else { return nil }
        let fields = line.split(separator: " ")
        guard
            fields.count >= 3, fields[0] == "GET", fields[1].hasPrefix("/callback?"),
            let url = URL(string: String(fields[1]), relativeTo: redirect)?.absoluteURL
        else { return nil }
        let response = "HTTP/1.1 200 OK\r\nConnection: close\r\n"
            + "Content-Type: text/plain\r\n\r\nReturn to Meatbox."
        await withCheckedContinuation { continuation in
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in
                continuation.resume()
            })
        }
        return url
    }
}
