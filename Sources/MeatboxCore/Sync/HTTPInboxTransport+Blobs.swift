import Foundation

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
}

final class BlobDelegate: NSObject, URLSessionDataDelegate, Sendable {
    let events: AsyncThrowingStream<BlobEvent, any Error>.Continuation

    init(_ events: AsyncThrowingStream<BlobEvent, any Error>.Continuation) {
        self.events = events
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
