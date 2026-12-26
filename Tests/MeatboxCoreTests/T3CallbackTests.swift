#if os(macOS)
    import Foundation
    @testable import MeatboxCore
    import Network
    import Testing

    struct T3CallbackTests {
        private func connect(to redirect: URL) async throws -> NWConnection {
            let port = try #require(redirect.port.flatMap { NWEndpoint.Port("\($0)") })
            let connection = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
            let (states, changes) = AsyncStream<NWConnection.State>.makeStream()
            connection.stateUpdateHandler = { changes.yield($0) }
            connection.start(queue: .global())
            for await state in states {
                if case .ready = state {
                    return connection
                }
                if case let .failed(error) = state {
                    throw error
                }
            }
            throw CancellationError()
        }

        private func ended(_ connection: NWConnection) async -> Bool {
            await withCheckedContinuation { continuation in
                connection.receive(
                    minimumIncompleteLength: 1, maximumLength: 1
                ) { bytes, _, complete, error in
                    continuation.resume(returning: bytes == nil && (complete || error != nil))
                }
            }
        }

        @Test(.timeLimit(.minutes(1)))
        func callbackArrivesBehindIdleClosedAndUnrelatedConnections() async throws {
            try await T3Callback.listen { redirect, callback in
                let idle = try await connect(to: redirect)
                defer { idle.cancel() }
                try await connect(to: redirect).cancel()
                let favicon = try await connect(to: redirect)
                defer { favicon.cancel() }
                favicon.send(
                    content: Data("GET /favicon.ico HTTP/1.1\r\n\r\n".utf8), completion: .idempotent
                )
                let requested = redirect.appending(queryItems: [
                    URLQueryItem(name: "code", value: "synthetic"),
                    URLQueryItem(name: "state", value: "synthetic"),
                ])
                async let page = URLSession.shared.data(from: requested)
                #expect(try await callback() == requested)
                #expect(try await String(data: page.0, encoding: .utf8) == "Return to Meatbox.")
                #expect(await ended(idle))
            }
        }
    }
#endif
