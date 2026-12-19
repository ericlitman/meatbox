import Foundation
@testable import MeatboxCore
import TearPBT
import Testing

private func liveContext(_ request: DecisionRequest) throws -> PermissionContext {
    try PermissionContext(review: PermissionReviewModel(request),
                          account: request.authority.recipientId, online: true, revoked: false)
}

func sealed(_ request: DecisionRequest) throws -> DecisionRequest {
    guard case let .permission(spec) = request.interaction,
          let expiry = request.revision.expiresAt
    else { throw ContractError.invalid("permission") }
    let digest = try PermissionReviewModel.batchDigest(request, spec, expiry)
    return try altered(request, field: "interaction", key: "batchDigest",
                       value: .string(digest.stringValue))
}

func permissionWithOpaqueIds() throws -> DecisionRequest {
    let project = try altered(permissionRequest(), field: "identity", key: "projectId",
                              value: .string("prj_studio"))
    let request = try altered(project, field: "identity", key: "requestId",
                              value: .string("req_recording"))
    return try sealed(altered(request, field: "interaction", key: "batchId",
                              value: .string("batch_takes")))
}

@Test func verifiedTermsAndDirection() throws {
    let request = try permissionWithOpaqueIds()
    let review = try PermissionReviewModel(request)
    guard case let .permission(spec) = request.interaction else {
        throw ContractError.invalid("permission")
    }
    #expect(review.heroAmount == "$10.00")
    #expect(review.summary == "One-time spending limit for Studio")
    #expect(review.rows.map(\.label) == [
        "Action", "Executor", "Vendor", "Payer", "Quantity & cap", "Fees", "Retries", "If declined",
        "Expires", "Project",
    ])
    #expect(review.rows.map(\.value) == [
        spec.action, spec.executorId, spec.vendor, spec.payer,
        "8 × \(spec.unit) · $1.25 per \(spec.unit)",
        "Fees included in limits", "No retries", spec.refusalOutcome,
        review.expiresAt.date.formatted(.dateTime.month(.abbreviated).day().year().hour().minute()
            .timeZone()),
        request.presentation.projectDisplay,
    ])
    let primary = [review.heroAmount, review.summary] + review.rows.flatMap { [$0.label, $0.value] }
    for raw in ["sha256:", "prj_", "req_", "batch_", review.expiresAt.stringValue] {
        #expect(!primary.contains { $0.contains(raw) })
    }
    let details = review.verificationDetails
    let inputs = spec.immutableInputs.indices.map { "Input \($0 + 1)" }
    #expect(details.map(\.label) == ["Batch", "Revision", "Batch digest", "Project ID",
                                     "Expires (UTC)"] + inputs)
    let batch = [spec.batchId, String(spec.batchRevision),
                 spec.batchDigest.stringValue, "prj_studio", review.expiresAt.stringValue]
    #expect(details.map(\.value) == batch + spec.immutableInputs.map(\.stringValue))
    let invalid = try altered(request, field: "interaction", key: "quantity", value: .number(9))
    #expect(throws: (any Error).self) { try PermissionReviewModel(invalid) }
    let choice = try mixedRequests()[0]
    #expect(throws: (any Error).self) { try PermissionReviewModel(choice) }
}

@Test func displayedTermsMatchExecutorBatchDigest() throws {
    let row = try fixture("permission-verified-batch.json", as: [FixtureRow].self)[0]
    guard case let .supported(verified) = row.request else {
        throw ContractError.invalid("permission")
    }
    _ = try PermissionReviewModel(verified)
    let unsealed = try altered(permissionRequest(), field: "interaction", key: "payer",
                               value: .string("Another payer"))
    #expect(throws: InboxError.self) { try PermissionReviewModel(unsealed) }
}

@Test func caplessBatchDigestMatchesExecutor() throws {
    let row = try fixture("permission-verified-batch.json", as: [FixtureRow].self)[0]
    guard case let .supported(verified) = row.request else {
        throw ContractError.invalid("permission")
    }
    let capless = try altered(verified, field: "interaction", key: "perItemCap", value: .null)
    guard case let .permission(spec) = capless.interaction,
          let expiry = capless.revision.expiresAt
    else { throw ContractError.invalid("permission") }
    #expect(spec.perItemCap == nil)
    #expect(try PermissionReviewModel.batchDigest(capless, spec, expiry).stringValue
        == "sha256:72711f518811e42004c265c3ff632a33468dd74d32e655130b7628d1ffcb804b")
}

@Test func confirmationInvalidation() async throws {
    let request = try permissionRequest()
    let live = try liveContext(request)
    let newCap: JSONValue = .object(["amount": .string("9.99"), "currency": .string("USD")])
    let changed = try [
        altered(request, field: "revision", key: "revision", value: .number(2)),
        altered(
            request,
            field: "revision",
            key: "expiresAt",
            value: .string("2098-01-01T00:00:00Z")
        ),
        altered(request, field: "interaction", key: "batchId", value: .string("replacement")),
        altered(request, field: "interaction", key: "batchRevision", value: .number(7)),
        altered(request, field: "interaction", key: "maxRetries", value: .number(2)),
        altered(request, field: "interaction", key: "totalCap", value: newCap),
        altered(request, field: "interaction", key: "payer", value: .string("Another payer")),
    ].map(sealed).map(liveContext)
    let blocked = try [
        PermissionContext(
            review: live.review,
            account: live.account,
            online: false,
            revoked: false
        ),
        PermissionContext(review: live.review, account: live.account, online: true, revoked: true),
        PermissionContext(
            review: live.review,
            account: AccountId("other"),
            online: true,
            revoked: false
        ),
    ]
    let contexts = changed + blocked
    try await checkPropertyAsync(Gen.int(in: 0 ... (contexts.count - 1))) { check, index in
        let rejected = try await MainActor.run {
            let session = try #require(PermissionReviewSession(reviewing: live))
            let token = try #require(session.activateConfirmation(in: live))
            session.update(contexts[index])
            session.update(live)
            return (try? session.consume(token, in: live, now: Date())) == nil
        }
        try check.assert(rejected)
    }
    await MainActor.run {
        for context in blocked {
            #expect(PermissionReviewSession(reviewing: context) == nil)
        }
        #expect(PermissionReviewSession(reviewing: live, now: live.deadline) == nil)
    }
}

@Test @MainActor func expiredAndDismissedTokens() throws {
    let live = try liveContext(permissionRequest())
    for expired in [true, false] {
        let session = try #require(PermissionReviewSession(reviewing: live))
        let token = try #require(session.activateConfirmation(in: live))
        #expect(session.activateConfirmation(in: live) == nil)
        if !expired {
            session.dismiss()
        }
        let now = expired ? live.deadline : Date()
        #expect(throws: (any Error).self) { try session.consume(token, in: live, now: now) }
        #expect(session.activateConfirmation(in: live) == nil)
    }
}

@Test @MainActor func firstAttemptConsumesEvenOnLostResponse() async throws {
    let request = try permissionRequest()
    let live = try liveContext(request)
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let account = AccountDirectory(root: root, accountId: live.account)
    let server = ReplayTransport(snapshot([request]))
    let engine = try SyncEngine(account: account, transport: server)
    try await engine.synchronize()
    let actions = InboxActionController(engine: engine)
    let session = try #require(PermissionReviewSession(reviewing: live))
    let token = try #require(session.activateConfirmation(in: live))
    let attempt: Void? = try? await session.submitPermissionAnswer(token, in: live, using: actions)
    #expect(attempt == nil)
    try await engine.synchronize()
    let replay: Void? = try? await session.submitPermissionAnswer(token, in: live, using: actions)
    #expect(replay == nil)
    #expect(await server.sends.count == 1)
    #expect(try await engine.current().0.journal.isEmpty)
}

@Test func expiryOnlyClosesPhasesThatAcceptDecisions() {
    let phases: [PermissionReviewPhase] = [
        .open, .submitting, .notSent, .uncertain, .stale, .checking, .expired, .done("Declined"),
    ]
    let expired = phases.map { $0.expiring() }
    #expect(expired == [
        .expired, .submitting, .expired, .uncertain, .stale, .checking, .expired, .done("Declined"),
    ])
}

@Test func checkAgainResolvesUncertainty() {
    let deadline = Date(timeIntervalSince1970: 1000)
    let before = deadline.addingTimeInterval(-1)
    let checking = PermissionReviewPhase.checking
    #expect(checking.checked(refreshed: true, deadline: deadline, now: before) == .open)
    #expect(checking.checked(refreshed: true, deadline: deadline, now: deadline) == .expired)
    #expect(checking.checked(refreshed: false, deadline: deadline, now: before) == .uncertain)
    let uncertain = PermissionReviewPhase.uncertain
    #expect(uncertain.checked(refreshed: true, deadline: deadline, now: before) == .uncertain)
}

@Test func submissionOutcomesMapToPhases() {
    let deadline = Date(timeIntervalSince1970: 1000)
    let before = deadline.addingTimeInterval(-1)
    let outcomes: [Result<String?, any Error>] = [
        .success("Declined"), .success(nil), .failure(InboxError.invalidAction("live")),
        .failure(InboxError.preflight([])), .failure(InboxError.cursorExpired),
    ]
    func phases(at now: Date) -> [PermissionReviewPhase] {
        outcomes.map { .submitted($0, deadline: deadline, now: now) }
    }
    let live = phases(at: before)
    let late = phases(at: deadline)
    #expect(live == [.done("Declined"), .open, .notSent, .notSent, .uncertain])
    #expect(late == [.done("Declined"), .expired, .expired, .expired, .uncertain])
}

@Test func confirmedRejectionsAreNotUncertain() {
    let deadline = Date(timeIntervalSince1970: 1000)
    let before = deadline.addingTimeInterval(-1)
    let outcomes: [(any Error, PermissionReviewPhase)] = [
        (InboxError.rejected(403, "forbidden"), .done("Not accepted")),
        (InboxError.rejected(422, "invalid_answer"), .done("Not accepted")),
        (InboxError.conflict("expired", 1, nil), .expired),
        (InboxError.conflict("already_answered", 1, nil), .done("Already answered")),
        (InboxError.conflict("stale_revision", 1, nil), .stale),
        (InboxError.rejected(409, "stale_revision"), .stale),
        (InboxError.rejected(500, "http_error"), .uncertain),
        (InboxError.rejected(401, "unauthorized"), .uncertain),
        (InboxError.rejected(429, "rate_limited"), .uncertain),
        (URLError(.timedOut), .uncertain),
        (URLError(.networkConnectionLost), .uncertain),
    ]
    for (error, phase) in outcomes {
        #expect(PermissionReviewPhase.submitted(.failure(error), deadline: deadline, now: before)
            == phase)
    }
}

@Test func staleRevisionKeepsCheckAgain() {
    let deadline = Date(timeIntervalSince1970: 1000)
    let before = deadline.addingTimeInterval(-1)
    let stale = PermissionReviewPhase.submitted(
        .failure(InboxError.conflict("stale_revision", 1, nil)), deadline: deadline, now: before
    )
    #expect(stale == .stale)
    #expect(stale.canCheckAgain)
    #expect(!stale.acceptsDecision)
    #expect(stale.message == "Request updated. Refresh to review.")
    #expect(PermissionReviewPhase.checking.checked(refreshed: true, deadline: deadline, now: before)
        == .open)
}

@Test func batchUnitsMayShareOneInput() throws {
    let request = try permissionRequest()
    guard case var .object(interaction) = try JSONValue(encoding: request.interaction),
          case let .array(inputs)? = interaction["immutableInputs"], let first = inputs.first
    else { throw ContractError.invalid("permission") }
    interaction["quantity"] = .number(2)
    interaction["immutableInputs"] = .array([first])
    interaction["totalCap"] = .object(["currency": .string("USD"), "amount": .string("2.50")])
    let shared = try sealed(altered(request, field: "interaction", value: .object(interaction)))
    guard case let .permission(spec) = shared.interaction else {
        throw ContractError.invalid("permission")
    }
    let review = try PermissionReviewModel(shared)
    let quantity = try #require(review.rows.first { $0.label == "Quantity & cap" })
    #expect(quantity.value.hasPrefix("2 × \(spec.unit)"))
    let input = try #require(review.verificationDetails.first { $0.label == "Input 1" })
    #expect(input.value == spec.immutableInputs[0].stringValue)
}

@Test func onlyReviewChangesResetPhase() throws {
    let request = try permissionRequest()
    let live = try liveContext(request)
    let offline = PermissionContext(
        review: live.review, account: live.account, online: false, revoked: false
    )
    let revoked = PermissionContext(
        review: live.review, account: live.account, online: true, revoked: true
    )
    let revised = try liveContext(sealed(altered(
        request, field: "revision", key: "revision", value: .number(2)
    )))
    for phase: PermissionReviewPhase in [.uncertain, .submitting, .checking] {
        #expect(phase.carried(from: live, to: offline) == phase)
        #expect(phase.carried(from: live, to: revoked) == phase)
        #expect(phase.carried(from: offline, to: live) == phase)
        #expect(phase.carried(from: live, to: revised) == .open)
    }
}
