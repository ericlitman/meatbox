import MeatboxCore
import SwiftUI

@MainActor @Observable
final class PermissionReviewState {
    var session: PermissionReviewSession?
    var submission: Task<Void, Never>?
    var phase = PermissionReviewPhase.open
}

struct PermissionReviewMacView: View {
    let context: PermissionContext
    let actions: InboxActionController
    let refresh: () async throws -> Void
    let reload: () async throws -> Void
    let prepareAdvance: () -> () async -> Void
    @Bindable var state: PermissionReviewState

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let message = state.phase.message {
                Text(verbatim: message)
            }
            if state.phase.canCheckAgain || state.phase == .checking {
                Button("Check again") { checkAgain() }
                    .disabled(state.phase == .checking)
            } else {
                PermissionActions(
                    secondary: "Decline", role: .destructive, cancel: { submit(nil) },
                    primary: "Review & authorize",
                    proceed: { state.session = PermissionReviewSession(reviewing: context) }
                )
                .disabled(!state.phase.acceptsDecision || !context.canSubmit(at: Date()))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .font(Appearance.body)
        .onKeyPress(.return) { .handled }
        .sheet(item: $state.session) { review in
            PermissionConfirmSheetMacView(review: context.review) {
                submit(review)
            }
            .disabled(!state.phase.acceptsDecision)
            .onDisappear { review.dismiss() }
        }
        .onChange(of: context) { old, new in
            closeReview()
            let carried = state.phase.carried(from: old, to: new)
            guard carried != state.phase else { return }
            state.submission?.cancel()
            state.submission = nil
            state.phase = carried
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
            state.phase = state.phase.expiring()
        }
    }

    private func closeReview() {
        state.session?.dismiss()
        state.session = nil
    }

    private func submit(_ review: PermissionReviewSession?) {
        guard state.phase.acceptsDecision, context.canSubmit(at: Date()) else { return }
        state.phase = .submitting
        let advance = prepareAdvance()
        state.submission = Task {
            let outcome: Result<String?, any Error>
            do {
                outcome = try await .success(send(review))
            } catch {
                outcome = .failure(error)
            }
            guard !Task.isCancelled else { return }
            state.submission = nil
            closeReview()
            state.phase = .submitted(outcome, deadline: context.deadline, now: Date())
            if case let .success(value) = outcome {
                if value != nil {
                    await advance()
                }
                try? await refresh()
            } else {
                try? await reload()
            }
        }
    }

    private func checkAgain() {
        guard state.phase.canCheckAgain else { return }
        state.phase = .checking
        state.submission = Task {
            let refreshed = await (try? refresh()) != nil
            guard !Task.isCancelled else { return }
            state.submission = nil
            state.phase = state.phase.checked(
                refreshed: refreshed,
                deadline: context.deadline,
                now: Date()
            )
        }
    }

    private func send(_ review: PermissionReviewSession?) async throws -> String? {
        guard let review else {
            try await actions.confirmPermission(for: context.review.request, approveOnce: false)
            return "Declined"
        }
        guard let token = review.activateConfirmation(in: context) else { return nil }
        try await review.submitPermissionAnswer(token, in: context, using: actions)
        return "Authorized once"
    }
}
