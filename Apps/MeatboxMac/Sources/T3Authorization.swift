import AppKit
import MeatboxCore
import Network
import Security

protocol T3GrantStore {
    func read(_ server: T3Server) throws -> T3Grant?
    func write(_ grant: T3Grant?, for server: T3Server) throws
}

struct T3Keychain: T3GrantStore {
    private func query(_ server: T3Server) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "Meatbox T3 OAuth",
         kSecAttrAccount as String: server.environmentId + " " + server.issuer,
         kSecAttrSynchronizable as String: false]
    }

    func read(_ server: T3Server) throws -> T3Grant? {
        var attributes = query(server)
        attributes[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess, let data = result as? Data else { throw PairingProblem.save }
        return try JSONDecoder().decode(T3Grant.self, from: data)
    }

    func write(_ grant: T3Grant?, for server: T3Server) throws {
        var attributes = query(server)
        guard let grant else {
            let status = SecItemDelete(attributes as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound
            else { throw PairingProblem.save }
            return
        }
        let changes = try [kSecValueData as String: JSONEncoder().encode(grant)]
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
    @MainActor static func copyPairingCode(_ server: T3Server) async throws {
        guard ["localhost", "127.0.0.1", "[::1]"].contains(server.endpoint.host() ?? "") else {
            throw T3Error.denied
        }
        let issued = try await T3Discovery.command(
            ["auth", "pairing", "create", "--json", "--ttl", "2m"], home: server.home
        )
        guard let credential = issued["credential"]?.string else { throw T3Error.invalidResponse }
        NSPasteboard.general.prepareForNewContents(with: .currentHostOnly)
        NSPasteboard.general.setString(credential, forType: .string)
    }

    static func authorize(
        _ server: T3Server,
        open: @escaping @MainActor @Sendable (URL) -> Bool = { NSWorkspace.shared.open($0) }
    ) async throws -> T3Grant {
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
