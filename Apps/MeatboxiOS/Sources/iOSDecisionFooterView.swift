import MeatboxCore
import SwiftUI

struct IOSDecisionFooterView: View {
    let draft: ReaderDraft
    let request: DecisionRequest
    let embeds: Bool
    let inline: Bool
    let base: EventId?
    @Binding var correcting: Bool
    @Binding var sending: Bool
    var body: some View {
        let visual = embeds && request.reviewsVisually
        let answer = visual ? draft.comparisonAnswer : draft.document.reply(
            for: request, wrapUp: draft.flag("wrapUp").wrappedValue
        )
        let controls = Group {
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
                        if let answer {
                            send(answer)
                        }
                    }
                )
            } else if correcting {
                Button("Cancel") { correcting = false }.buttonStyle(.bordered)
                    .controlSize(.large)
            }
        }
        .disabled(sending)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, inline ? Appearance.inset : nil)
        .padding(.vertical, 8)
        if inline {
            controls
        } else {
            controls.background(.bar)
                .overlay(alignment: .top) { ReaderDivider() }
        }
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
