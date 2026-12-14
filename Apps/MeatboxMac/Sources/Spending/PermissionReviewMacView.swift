import MeatboxCore
import SwiftUI

struct PermissionReviewMacView: View {
    let context: PermissionContext
    let actions: InboxActionController
    let refresh: () async throws -> Void
    let reload: () async throws -> Void
    @State private var session: PermissionReviewSession?
    @State private var submission: Task<Void, Never>?
    @State private var phase = PermissionReviewPhase.open

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(context.review.totalCap).font(.largeTitle.bold())
                ForEach(context.review.terms.indices, id: \.self) { index in
                    Text(verbatim: context.review.terms[index])
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let message = phase.message {
                    Text(verbatim: message)
                }
                if phase.canCheckAgain || phase == .checking {
                    Button("Check again") { checkAgain() }
                        .disabled(phase == .checking)
                } else {
                    Group {
                        Button("Decline", role: .destructive) { submit(nil) }
                        Button {
                            session = PermissionReviewSession(reviewing: context)
                        } label: {
                            Text("Review spending authorization…")
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .disabled(!phase.acceptsDecision || !context.canSubmit(at: Date()))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }
        .onKeyPress(.return) { .handled }
        .sheet(item: $session) { review in
            PermissionConfirmSheetMacView(review: context.review) {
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
            if case .success = outcome {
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
            return "Declined"
        }
        guard let token = review.activateConfirmation(in: context) else { return nil }
        try await review.submitPermissionAnswer(token, in: context, using: actions)
        return "Authorized once"
    }
}
