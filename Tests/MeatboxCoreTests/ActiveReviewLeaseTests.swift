import Foundation
@testable import MeatboxCore
import Testing

@Test @MainActor func activeReviewsTrackEachSurfaceAndRenewTheirLease() async throws {
    let requests = try mixedRequests()
    let first = requests[0].identity.requestId
    let second = requests[1].identity.requestId
    let server = PushFixture(snapshot([requests[1]]), account: requests[1].authority.recipientId)
    let name = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let controller = try NotificationController(
        transport: server, center: NotificationFixture(), deviceId: DeviceId("test"),
        platform: .macos, environment: .sandbox, foreground: { true }, preferences: defaults,
        leaseRenewal: .milliseconds(40)
    )
    let left = UUID()
    let right = UUID()
    await controller.setActiveReview(first, surface: left)
    await controller.setActiveReview(second, surface: right)
    await controller.readerDismissed(surface: right)
    #expect(controller.state.review?.requestId == first)
    await controller.suspendReview()
    #expect(controller.state.review == nil)
    await controller.resumeReview()
    #expect(controller.state.review?.requestId == first)
    let asserted = await server.leases.count
    try await server.waitForLeases(asserted + 1)
    let leases = await server.leases
    let changes = leases.enumerated()
        .filter { $0.offset == 0 || leases[$0.offset - 1] != $0.element }
    #expect(changes.map(\.element) == [first, second, first, nil, first])
    #expect(leases.count > asserted && leases.last == first)
    let renewal = try #require(controller.renewal)
    await controller.readerDismissed(surface: left)
    #expect(renewal.isCancelled)
    #expect(controller.renewal == nil)
    #expect(controller.state.review == nil)
    let settled = await server.leases.count
    await renewal.value
    #expect(await server.leases.last == .some(nil))
    #expect(await server.leases.count == settled)
}

@Test @MainActor func deactivatedControllerCannotRestartAReview() async throws {
    let request = try mixedRequests()[1]
    let server = PushFixture(snapshot([request]), account: request.authority.recipientId)
    let controller = try NotificationController(
        transport: server, center: NotificationFixture(), deviceId: DeviceId("test"),
        platform: .ios, environment: .sandbox, foreground: { true }
    )
    await controller.setActiveReview(request.identity.requestId, surface: UUID())
    await controller.leaveAccount()
    await controller.setActiveReview(request.identity.requestId, surface: UUID())
    await controller.resumeReview()
    try await server.waitForLeases(2)
    #expect(await server.leases == [request.identity.requestId, nil])
    #expect(controller.state.review == nil)
}
