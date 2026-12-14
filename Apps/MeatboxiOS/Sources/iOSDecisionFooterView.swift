import MeatboxCore
import SwiftUI

struct IOSDecisionFooterView: View {
    let draft: ReaderDraft
    let request: DecisionRequest
    @Binding var correcting: Bool
    @Binding var asking: Bool
    @Binding var confirming: Bool
    @Binding var sending: Bool
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout()) :
            AnyLayout(HStackLayout(spacing: 12))
        layout {
            if request.revision.state == .open {
                Button("Ask Back") { asking = true }.frame(minHeight: 44)
            } else {
                Button("Cancel") { correcting = false }.frame(minHeight: 44)
            }
            if case .permission = request.interaction {
                Button { confirming = true } label: {
                    Text("Review permission")
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .disabled(draft.store.freshness != .live)
            } else {
                let answer = try? draft.answer()
                let presenter = DecisionActionPresenter(
                    request,
                    choice: draft.document.selectedChoiceId
                )
                let title = draft.document.selectedChoiceId == nil ? presenter.primary :
                    "Send · \(presenter.primary)"
                Button {
                    if let answer {
                        send(answer)
                    }
                } label: {
                    Text(correcting ? "Send correction" : title)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .disabled(answer == nil)
            }
        }
        .disabled(sending)
        .frame(maxWidth: .infinity)
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private func send(_ answer: AnswerPayload) {
        guard !sending else { return }
        sending = true
        Task {
            defer { sending = false }
            do {
                try await draft.store.perform { controller in
                    if correcting {
                        try await controller.correct(answer, for: request)
                    } else {
                        try await controller.answer(answer, for: request)
                    }
                }
                correcting = false
            } catch {
                draft.report(error)
            }
        }
    }
}

struct PermissionTerms: View {
    let spec: PermissionSpec
    let revision: Revision

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(spec.action).font(.headline)
            Text("Payer · \(spec.payer)")
            Text("Vendor · \(spec.vendor)")
            Text("Quantity · \(spec.quantity) \(spec.unit)")
            Text("Per item · \(spec.perItemCap?.display ?? "No separate cap")")
            Text("Total cap · \(spec.totalCap.display)").font(.headline)
            Text(spec.feesIncluded ? "Fees included" : "Fees not included")
            Text("Maximum retries · \(spec.maxRetries)")
            if let expiry = revision.expiresAt {
                Text("Expires \(expiry.instant.formatted(date: .long, time: .standard))")
            }
            Text("If declined · \(spec.refusalOutcome)")
            Text("Executor · \(spec.executorId)")
            Text("Batch \(spec.batchId) · Revision \(spec.batchRevision)")
            Text(spec.batchDigest.stringValue).font(.footnote.monospaced())
            ForEach(spec.immutableInputs.indices, id: \.self) { index in
                Text("Input \(index + 1) · \(spec.immutableInputs[index].stringValue)")
                    .font(.footnote.monospaced())
            }
        }
        .monospacedDigit()
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct PermissionReview: View {
    let draft: ReaderDraft
    let request: DecisionRequest
    let spec: PermissionSpec
    @Environment(\.dismiss) private var dismiss
    @State private var sending = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    PermissionTerms(spec: spec, revision: request.revision)
                    Button {
                        confirm(true)
                    } label: {
                        Text("Authorize \(spec.vendor) once up to \(spec.totalCap.display)")
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .buttonStyle(.borderedProminent)
                    Button("Decline", role: .destructive) { confirm(false) }
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .padding()
                .disabled(sending || draft.store.freshness != .live)
            }
            .navigationTitle("Review permission")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Cancel") { dismiss() }.disabled(sending) }
            .interactiveDismissDisabled(sending)
        }
    }

    private func confirm(_ approve: Bool) {
        guard !sending else { return }
        sending = true
        Task {
            do {
                try await draft.store.perform {
                    try await $0.confirmPermission(for: request, approveOnce: approve)
                }
            } catch {
                draft.report(error)
            }
            dismiss()
        }
    }
}

extension ReaderDraft {
    func report(_ error: Error) {
        if case let InboxError.preflight(issues) = error, let first = issues.first {
            issue = "\(first.message) \(first.fix)"
        } else if store.cache.journal.contains(where: { $0.requestId == document.requestId }) {
            issue = nil
        } else {
            issue = "Couldn’t confirm the change. Refresh and review this request."
        }
    }
}
