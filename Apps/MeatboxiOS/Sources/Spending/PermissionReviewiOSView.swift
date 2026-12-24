import MeatboxCore
import SwiftUI

struct PermissionReviewiOSView: View {
    let context: PermissionContext
    let actions: InboxActionController
    let relayed: Bool
    let refresh: () async throws -> Void
    let reload: () async throws -> Void
    let answered: () async -> Void
    @State private var session: PermissionReviewSession?
    @State private var submission: Task<Void, Never>?
    @State private var phase = PermissionReviewPhase.open

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            PermissionHeroCard(review: context.review)
            PermissionTermsGroup(rows: context.review.rows)
            VerificationDetailsDisclosure(review: context.review)
            if let message = phase.message {
                Text(verbatim: message)
            }
            if phase.canCheckAgain || phase == .checking {
                Button("Check again") { checkAgain() }
                    .disabled(phase == .checking)
            } else {
                PermissionActions(
                    secondary: "Decline", role: .destructive, cancel: { submit(nil) },
                    primary: "Review & authorize",
                    proceed: { session = PermissionReviewSession(reviewing: context) }
                )
                .disabled(!phase.acceptsDecision || !context.canSubmit(at: Date()))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .decisionBoundary()
        .font(Appearance.body)
        .onKeyPress(.return) { .handled }
        .sheet(item: $session) { review in
            PermissionConfirmSheetiOSView(review: context.review) {
                submit(review)
            }
            .disabled(!phase.acceptsDecision)
            .onDisappear { review.dismiss() }
        }
        .onChange(of: context) { old, new in
            closeReview()
            let carried = phase.carried(from: old, to: new)
            guard carried != phase else { return }
            submission?.cancel()
            submission = nil
            phase = carried
        }
        .onDisappear { closeReview() }
        .task(id: context.review) {
            var remaining = context.deadline.timeIntervalSinceNow
            while remaining > 0 {
                try? await Task.sleep(for: .seconds(max(0.05, remaining)))
                guard !Task.isCancelled else { return }
                remaining = context.deadline.timeIntervalSinceNow
            }
            closeReview()
            phase = phase.expiring()
        }
    }

    private func closeReview() {
        session?.dismiss()
        session = nil
    }

    private func submit(_ review: PermissionReviewSession?) {
        guard phase.acceptsDecision, context.canSubmit(at: Date()) else { return }
        phase = .submitting
        submission = Task {
            let outcome: Result<String?, any Error>
            do {
                outcome = try await .success(send(review))
            } catch {
                outcome = .failure(error)
            }
            guard !Task.isCancelled else { return }
            submission = nil
            closeReview()
            phase = .submitted(outcome, deadline: context.deadline, now: Date())
            if case let .success(value) = outcome {
                if value != nil {
                    await answered()
                }
                try? await refresh()
            } else {
                try? await reload()
            }
        }
    }

    private func checkAgain() {
        guard phase.canCheckAgain else { return }
        phase = .checking
        submission = Task {
            let refreshed = await (try? refresh()) != nil
            guard !Task.isCancelled else { return }
            submission = nil
            phase = phase.checked(refreshed: refreshed, deadline: context.deadline, now: Date())
        }
    }

    private func send(_ review: PermissionReviewSession?) async throws -> String? {
        guard let review else {
            try await actions.confirmPermission(for: context.review.request, approveOnce: false)
            return relayed ? InboxStatus.waitingForMac.rawValue : "Declined"
        }
        guard let token = review.activateConfirmation(in: context) else { return nil }
        try await review.submitPermissionAnswer(token, in: context, using: actions)
        return relayed ? InboxStatus.waitingForMac.rawValue : "Authorized once"
    }
}
