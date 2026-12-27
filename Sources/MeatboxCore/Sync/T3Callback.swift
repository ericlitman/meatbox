#if os(macOS)
    import Foundation
    import Network

    enum T3Callback {
        static func listen<Result: Sendable>(
            _ body: @Sendable (URL, @escaping @Sendable () async throws -> URL) async throws
                -> Result
        ) async throws -> Result {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            let listener = try NWListener(using: parameters)
            let (ports, ready) = AsyncThrowingStream<UInt16, Error>.makeStream()
            let (connections, incoming) = AsyncThrowingStream<NWConnection, Error>.makeStream()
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
            listener.newConnectionHandler = { connection in
                if case .terminated = incoming.yield(connection) {
                    connection.cancel()
                }
            }
            listener.start(queue: .global())
            defer { listener.cancel() }
            var iterator = ports.makeAsyncIterator()
            guard
                let port = try await iterator.next(),
                let redirect = URL(string: "http://127.0.0.1:\(port)/callback")
            else { throw T3Error.unreachable }
            return try await body(redirect) { try await first(in: connections, redirect: redirect) }
        }

        private static func first(
            in connections: AsyncThrowingStream<NWConnection, Error>, redirect: URL
        ) async throws -> URL {
            let (callbacks, found) = AsyncThrowingStream<URL, Error>.makeStream()
            return try await withThrowingTaskGroup(of: Void.self) { group in
                defer { group.cancelAll() }
                group.addTask {
                    await withDiscardingTaskGroup { requests in
                        do {
                            for try await connection in connections {
                                requests.addTask {
                                    if let url = await callback(connection, redirect: redirect) {
                                        found.yield(url)
                                    }
                                }
                            }
                            found.finish()
                        } catch {
                            found.finish(throwing: error)
                        }
                    }
                }
                for try await url in callbacks {
                    return url
                }
                throw T3Error.unreachable
            }
        }

        private static func callback(_ connection: NWConnection, redirect: URL) async -> URL? {
            defer { connection.cancel() }
            return await withTaskCancellationHandler {
                connection.start(queue: .global())
                var data = Data()
                while !data.contains(10) {
                    let chunk: Data? = await withCheckedContinuation { continuation in
                        connection.receive(
                            minimumIncompleteLength: 1,
                            maximumLength: 65536
                        ) { bytes, _, _, _ in
                            continuation.resume(returning: bytes)
                        }
                    }
                    guard let chunk else { return nil }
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
                    connection.send(
                        content: Data(response.utf8),
                        completion: .contentProcessed { _ in continuation.resume() }
                    )
                }
                return url
            } onCancel: {
                connection.cancel()
            }
        }
    }
#endif
