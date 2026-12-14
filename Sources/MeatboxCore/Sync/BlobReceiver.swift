import Foundation
import os

final class BlobReceiver: NSObject, URLSessionDataDelegate, Sendable {
    private struct State {
        var response: CheckedContinuation<URLResponse, any Error>?
        var disposition: (@Sendable (URLSession.ResponseDisposition) -> Void)?
        var finished: CheckedContinuation<UInt64, any Error>?
        var outcome: Result<UInt64, any Error>?
        var limit: UInt64 = 0
        var written: UInt64 = 0
        var failure: (any Error)?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let write: @Sendable (Data) throws -> Void
    private let progress: @Sendable (Int64) -> Void

    init(
        write: @escaping @Sendable (Data) throws -> Void,
        progress: @escaping @Sendable (Int64) -> Void
    ) {
        self.write = write
        self.progress = progress
    }

    func response(from task: URLSessionDataTask) async throws -> URLResponse {
        try await withCheckedThrowingContinuation { continuation in
            state.withLock { $0.response = continuation }
            task.resume()
        }
    }

    func decide(_ limit: UInt64?) {
        let handler = state.withLock { current in
            current.limit = limit ?? 0
            defer { current.disposition = nil }
            return current.disposition
        }
        handler?(limit == nil ? .cancel : .allow)
    }

    func finished() async throws -> UInt64 {
        try await withCheckedThrowingContinuation { continuation in
            let outcome = state.withLock { current in
                if current.outcome == nil {
                    current.finished = continuation
                }
                return current.outcome
            }
            if let outcome {
                continuation.resume(with: outcome)
            }
        }
    }

    func urlSession(
        _: URLSession,
        task _: URLSessionTask,
        willPerformHTTPRedirection _: HTTPURLResponse,
        newRequest _: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(
        _: URLSession,
        dataTask _: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        let waiting = state.withLock { current in
            current.disposition = completionHandler
            defer { current.response = nil }
            return current.response
        }
        waiting?.resume(returning: response)
    }

    func urlSession(_: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let fits = state.withLock { current -> Bool? in
            guard current.failure == nil else { return nil }
            return current.limit - current.written >= UInt64(data.count)
        }
        guard let fits else { return }
        do {
            guard fits else { throw InboxError.invalidMedia }
            try write(data)
        } catch {
            state.withLock { $0.failure = $0.failure ?? error }
            dataTask.cancel()
            return
        }
        let total = state.withLock { current in
            current.written += UInt64(data.count)
            return current.written
        }
        progress(Int64(total))
    }

    func urlSession(
        _: URLSession,
        task _: URLSessionTask,
        didCompleteWithError error: (any Error)?
    ) {
        let (response, finished, outcome) = state.withLock { current in
            let outcome: Result<UInt64, any Error> = if let failure = current.failure ?? error {
                .failure(failure)
            } else {
                .success(current.written)
            }
            current.outcome = outcome
            defer {
                current.response = nil
                current.finished = nil
            }
            return (current.response, current.finished, outcome)
        }
        if case let .failure(failure) = outcome {
            response?.resume(throwing: failure)
        } else {
            response?.resume(throwing: URLError(.badServerResponse))
        }
        finished?.resume(with: outcome)
    }
}
