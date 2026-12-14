import MeatboxCore
import SwiftUI

struct PermissionReviewMacView: View {
    let context: PermissionContext
    let actions: InboxActionController
    @State private var session: PermissionReviewSession?
    @State private var sending = false
    @State private var result: String?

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
                Button("Decline", role: .destructive) { submit(nil) }
                Button {
                    session = PermissionReviewSession(reviewing: context)
                } label: {
                    Text("Review spending authorization…")
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }
        .disabled(sending || result != nil || !context.canSubmit(at: Date()))
        .onKeyPress(.return) { .handled }
        .sheet(item: $session) { review in
            PermissionConfirmSheetMacView(review: context.review) {
                submit(review)
            }
            .disabled(sending)
            .onDisappear { review.dismiss() }
        }
        .onChange(of: context) {
            closeReview()
            result = nil
        }
        .onDisappear { closeReview() }
        .task(id: context) {
            let remaining = context.deadline.timeIntervalSinceNow
            if remaining > 0 {
                try? await Task.sleep(for: .seconds(remaining))
            }
            guard !Task.isCancelled else { return }
            closeReview()
            result = "Permission expired"
        }
    }

    private func closeReview() {
        session?.dismiss()
        session = nil
    }

    private func submit(_ review: PermissionReviewSession?) {
        guard !sending, context.canSubmit(at: Date()) else { return }
        sending = true
        Task {
            defer {
                sending = false
                closeReview()
            }
            do {
                if let review {
                    guard let token = review.activateConfirmation(in: context) else { return }
                    try await review.submitPermissionAnswer(token, in: context, using: actions)
                } else {
                    try await actions.confirmPermission(
                        for: context.review.request,
                        approveOnce: false
                    )
                }
                result = review == nil ? "Declined" : "Authorized once"
            } catch {
                result = "Could not confirm the result. Refresh before reviewing again."
            }
        }
    }
}
