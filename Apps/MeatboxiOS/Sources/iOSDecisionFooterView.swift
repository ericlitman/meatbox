import MeatboxCore
import SwiftUI

struct IOSDecisionFooterView: View {
    let draft: ReaderDraft
    let request: DecisionRequest
    let embeds: Bool
    @Binding var correcting: Bool
    @Binding var asking: Bool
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
            if !embeds {
                let answer = draft.answer()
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
