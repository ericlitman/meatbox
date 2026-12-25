import MeatboxCore
import SwiftUI

struct IOSDecisionFooterView: View {
    let draft: ReaderDraft
    let request: DecisionRequest
    let embeds: Bool
    let inline: Bool
    @Binding var correcting: Bool
    @Binding var sending: Bool
    let submit: @MainActor (AnswerPayload) async -> Void
    var body: some View {
        let visual = embeds && request.reviewsVisually
        let answer = visual ? draft.comparisonAnswer : draft.document.reply(
            for: request, wrapUp: draft.flag("wrapUp").wrappedValue
        )
        Group {
            if !embeds || visual {
                let ready = draft.replyFiles.ready(draft.document, for: request)
                let enabled = answer != nil && ready
                let hint = enabled ? nil : draft.document.sendHint(
                    for: request,
                    correcting: correcting
                )
                DecisionButtons(
                    correcting: correcting, enabled: enabled, hint: hint,
                    cancel: { correcting = false },
                    send: {
                        guard let answer, !sending else { return }
                        sending = true
                        Task {
                            defer { sending = false }
                            await submit(answer)
                        }
                    }
                )
            } else if correcting {
                Button("Cancel") { correcting = false }.buttonStyle(.bordered)
                    .controlSize(.large)
            }
        }
        .disabled(sending)
        .readerFooter(inline: inline)
    }
}

extension View {
    @ViewBuilder func readerFooter(inline: Bool) -> some View {
        let controls = frame(maxWidth: .infinity)
            .padding(.horizontal, inline ? 0 : nil)
            .padding(.vertical, 8)
        if inline {
            controls
        } else {
            controls.background(.bar)
                .overlay(alignment: .top) { ReaderDivider() }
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
