import MeatboxCore
import SwiftUI

struct IOSDecisionFooterView: View {
    let draft: ReaderDraft
    let request: DecisionRequest
    let embeds: Bool
    let base: EventId?
    @Binding var correcting: Bool
    @Binding var sending: Bool
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout()) :
            AnyLayout(HStackLayout(spacing: 12))
        let visual = embeds && request.reviewsVisually
        let answer = visual ? draft.comparisonAnswer : draft.answer()
        VStack(alignment: .leading, spacing: 4) {
            if correcting, !embeds || visual, !request.changesAnswer(answer) {
                Text(ReplyStrings.unchanged(request)).font(.footnote)
                    .foregroundStyle(Appearance.detail)
            }
            layout {
                if correcting {
                    Button("Cancel") { correcting = false }.buttonStyle(.bordered)
                        .controlSize(.large)
                }
                if !embeds || visual {
                    let selected = answer?.choiceId ?? draft.document.selectedChoiceId
                    let presenter = DecisionActionPresenter(
                        request,
                        choice: selected
                    )
                    let title = selected == nil ? "Send" : "Send · \(presenter.primary)"
                    let empty = !correcting && answer == nil && selected == nil
                    if empty, case .choice = request.interaction {
                        Text("Select an option").font(Appearance.metadata)
                            .foregroundStyle(Appearance.detail)
                    }
                    Button {
                        if let answer {
                            send(answer)
                        }
                    } label: {
                        Text(correcting ? request.updateTitle(answer) : title)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, minHeight: 40)
                    }
                    .buttonStyle(ReaderButton(primary: true))
                    .disabled(answer == nil || (correcting && !request.changesAnswer(answer)))
                }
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
        let (target, base) = (request, correcting ? base : nil)
        Task {
            defer { sending = false }
            do {
                try await draft.store.perform {
                    try await $0.submit(answer, for: target, correcting: base)
                }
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
