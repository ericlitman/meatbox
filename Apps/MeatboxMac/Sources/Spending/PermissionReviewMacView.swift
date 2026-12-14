import MeatboxCore
import SwiftUI

struct PermissionReviewMacView: View {
    let context: PermissionContext
    let actions: InboxActionController
    let refresh: () async throws -> Void
    @State private var session: PermissionReviewSession?
    @State private var submission: Task<Void, Never>?
    @State private var result: String?
    @State private var notice: String?
    @State private var unconfirmed = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(context.review.totalCap).font(.largeTitle.bold())
                ForEach(context.review.terms.indices, id: \.self) { index in
                    Text(verbatim: context.review.terms[index])
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let result {
                    Text(verbatim: result)
                }
                if let notice {
                    Text(verbatim: notice)
                }
                if unconfirmed {
                    Text("Could not confirm the result.")
                    Button("Check again") { checkAgain() }
                } else {
                    Button("Decline", role: .destructive) { submit(nil) }
                    Button {
                        session = PermissionReviewSession(reviewing: context)
                    } label: {
                        Text("Review spending authorization…")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }
        .disabled(submission != nil || result != nil || !context.canSubmit(at: Date()))
        .onKeyPress(.return) { .handled }
        .sheet(item: $session) { review in
            PermissionConfirmSheetMacView(review: context.review) {
                submit(review)
            }
            .disabled(submission != nil)
            .onDisappear { review.dismiss() }
        }
        .onChange(of: context) {
            submission?.cancel()
            submission = nil
            closeReview()
            result = nil
            notice = nil
            unconfirmed = false
        }
        .onDisappear { closeReview() }
        .task(id: context) {
            var remaining = context.deadline.timeIntervalSinceNow
            while remaining > 0 {
                try? await Task.sleep(for: .seconds(max(0.05, remaining)))
                guard !Task.isCancelled else { return }
                remaining = context.deadline.timeIntervalSinceNow
            }
            closeReview()
            if result == nil {
                result = "Permission expired"
            }
        }
    }

    private func closeReview() {
        session?.dismiss()
        session = nil
    }

    private func submit(_ review: PermissionReviewSession?) {
        guard submission == nil, context.canSubmit(at: Date()) else { return }
        notice = nil
        submission = Task {
            var outcome: String?
            var unsent = false
            var lost = false
            do {
                outcome = try await send(review)
            } catch InboxError.invalidAction, InboxError.preflight {
                unsent = true
            } catch {
                lost = true
            }
            guard !Task.isCancelled else { return }
            submission = nil
            closeReview()
            result = outcome ?? result
            unconfirmed = lost
            notice = unsent ? "Not sent. Try again." : nil
        }
    }

    private func checkAgain() {
        guard submission == nil else { return }
        submission = Task {
            let refreshed = await (try? refresh()) != nil
            guard !Task.isCancelled else { return }
            submission = nil
            unconfirmed = !refreshed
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
