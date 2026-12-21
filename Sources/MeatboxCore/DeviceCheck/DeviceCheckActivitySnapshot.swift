import Foundation

public struct DeviceCheckActivitySnapshot: Equatable, Sendable {
    public let requestId: RequestId
    public let accountId: AccountId
    public let build: String
    public let checked: Int
    public let total: Int
    public let expiresAt: Date?
    public let returnURL: URL?

    public init?(request: DecisionRequest, document: DraftDocument, now: Date = Date()) {
        guard request.revision.state == .open, case let .buildCheck(spec) = request.interaction,
              request.outcome == nil,
              request.revision.expiresAt.map({ $0.date > now }) ?? true else { return nil }
        let engine = DeviceCheckEngine(spec: spec, document: document)
        requestId = request.identity.requestId
        accountId = request.authority.recipientId
        build = spec.requiredBuild
        checked = engine.observedBuild == build ? spec.checks.count {
            [.pass, .fail].contains(engine.result(for: $0.id).status)
        } : 0
        total = spec.checks.count
        expiresAt = request.revision.expiresAt?.date
        returnURL = try? InboxActionController.cardLink(for: request)
    }

    public var displayBuild: String? {
        build.wholeMatch(of: /[0-9]+(?:\.[0-9]+)*/) == nil ? nil : build
    }
}
