import Foundation
import os

extension HTTPURLResponse {
    func servedRange(from offset: UInt64) throws -> UInt64 {
        guard let served = value(forHTTPHeaderField: "Content-Range"),
              let parts = served.wholeMatch(of: /bytes ([0-9]+)-([0-9]+)\/([0-9]+|\*)/),
              UInt64(parts.1) == offset, let last = UInt64(parts.2), last >= offset,
              parts.3 == "*" || UInt64(parts.3).map({ $0 > last }) == true
        else { throw InboxError.rejected(statusCode, "blob") }
        let (length, overflow) = (last - offset).addingReportingOverflow(1)
        guard !overflow else { throw InboxError.invalidMedia }
        return length
    }
}

enum BlobEvent: Sendable {
    case response(URLResponse)
    case data(Data)
}

struct BlobBody: Sendable {
    let start: UInt64
    let declaredLength: UInt64?
    let events: AsyncThrowingStream<BlobEvent, any Error>
    let flow: BlobFlow

    func forEachChunk(_ body: (Data) throws -> Void) async throws {
        for try await case let .data(chunk) in events {
            try body(chunk)
            flow.consumed(chunk.count)
        }
    }
}

final class BlobFlow: Sendable {
    static let highWater = 256 * 1024
    private struct State {
        var buffered = 0
        var paused = false
    }

    private let task: URLSessionDataTask
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(_ task: URLSessionDataTask) {
        self.task = task
    }

    func received(_ count: Int) {
        state.withLock { current in
            current.buffered += count
            if !current.paused, current.buffered >= Self.highWater {
                current.paused = true
                task.suspend()
            }
        }
    }

    func consumed(_ count: Int) {
        state.withLock { current in
            current.buffered -= count
            if current.paused, current.buffered < Self.highWater / 2 {
                current.paused = false
                task.resume()
            }
        }
    }
}

final class BlobDelegate: NSObject, URLSessionDataDelegate, Sendable {
    let events: AsyncThrowingStream<BlobEvent, any Error>.Continuation
    let flow: BlobFlow

    init(_ events: AsyncThrowingStream<BlobEvent, any Error>.Continuation, flow: BlobFlow) {
        self.events = events
        self.flow = flow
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
        events.yield(.response(response))
        completionHandler(.allow)
    }

    func urlSession(_: URLSession, dataTask _: URLSessionDataTask, didReceive data: Data) {
        flow.received(data.count)
        events.yield(.data(data))
    }

    func urlSession(
        _: URLSession,
        task _: URLSessionTask,
        didCompleteWithError error: (any Error)?
    ) {
        events.finish(throwing: error)
    }
}

final class TransferDelegate: NSObject, URLSessionDownloadDelegate {
    private let received = OSAllocatedUnfairLock(initialState: Int64(0))
    private let progress: @Sendable (Int64) -> Void

    init(progress: @escaping @Sendable (Int64) -> Void = { _ in }) {
        self.progress = progress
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
        downloadTask _: URLSessionDownloadTask,
        didWriteData _: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite _: Int64
    ) {
        let count = received.withLock {
            $0 = max($0, totalBytesWritten)
            return $0
        }
        progress(count)
    }

    func urlSession(
        _: URLSession,
        downloadTask _: URLSessionDownloadTask,
        didFinishDownloadingTo _: URL
    ) {}
}
