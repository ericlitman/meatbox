import Foundation
@testable import MeatboxCore
import Testing

func waitUntil(
    _ expectation: @autoclosure () -> String,
    timeout: Duration = .seconds(30),
    isolation _: isolated (any Actor)? = #isolation,
    sourceLocation: SourceLocation = #_sourceLocation,
    _ condition: () async -> Bool
) async throws {
    let deadline = ContinuousClock.now + timeout
    while await !condition() {
        try #require(ContinuousClock.now < deadline,
                     "Timed out after \(timeout) waiting for \(expectation())",
                     sourceLocation: sourceLocation)
        try await Task.sleep(for: .milliseconds(1))
    }
}

func blank(_ request: DecisionRequest) -> DraftDocument {
    DraftDocument(request: request, updatedAt: request.revision.updatedAt)
}

extension DraftTransport {
    func getDraft(_: RequestId, baseRevision _: UInt32) async throws -> RemoteDraft? {
        nil
    }
}

struct OfflineDraftTransport: DraftTransport {
    func putDraft(_: DraftDocument, expectedVersion _: UInt64) throws -> RemoteDraft {
        throw URLError(.notConnectedToInternet)
    }
}
