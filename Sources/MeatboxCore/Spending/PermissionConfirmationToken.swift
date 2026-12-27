import Foundation

public struct PermissionConfirmationToken: Equatable, Sendable {
    fileprivate let id = UUID()
    fileprivate let review: PermissionReviewModel
}

public struct PermissionContext: Equatable, Sendable {
    public let review: PermissionReviewModel
    public let account: AccountId
    public let online: Bool
    public let revoked: Bool

    public init(review: PermissionReviewModel, account: AccountId, online: Bool, revoked: Bool) {
        self.review = review
        self.account = account
        self.online = online
        self.revoked = revoked
    }

    public func canSubmit(at date: Date) -> Bool {
        online && !revoked && account == review.request.authority.recipientId
            && date < review.expiresAt.date
    }

    public var deadline: Date {
        review.expiresAt.date
    }
}

@MainActor
public final class PermissionReviewSession: Identifiable {
    private let context: PermissionContext
    private var active = true
    private var issued: PermissionConfirmationToken?

    public init?(reviewing context: PermissionContext, now: Date = Date()) {
        guard context.canSubmit(at: now) else { return nil }
        self.context = context
    }

    public func dismiss() {
        active = false
        issued = nil
    }

    public func update(_ current: PermissionContext, now: Date = Date()) {
        if current != context || !current.canSubmit(at: now) {
            dismiss()
        }
    }

    public func activateConfirmation(
        in current: PermissionContext, now: Date = Date()
    ) -> PermissionConfirmationToken? {
        update(current, now: now)
        guard active, issued == nil else { return nil }
        let token = PermissionConfirmationToken(review: context.review)
        issued = token
        return token
    }

    func consume(
        _ token: PermissionConfirmationToken, in current: PermissionContext, now: Date
    ) throws -> DecisionRequest {
        defer { dismiss() }
        update(current, now: now)
        guard active, issued == token
        else { throw InboxError.invalidAction("Refresh and confirm this permission again.") }
        return token.review.request
    }

    public func submitPermissionAnswer(
        _ token: PermissionConfirmationToken, in current: PermissionContext,
        using actions: InboxActionController
    ) async throws {
        let request = try consume(token, in: current, now: Date())
        try await actions.confirmPermission(for: request, approveOnce: true)
    }
}
