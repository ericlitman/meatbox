import MeatboxCore
import SwiftUI

struct IOSDecisionControlsView: View {
    let draft: ReaderDraft
    let files: AttachmentStore?
    let editable: Bool

    var body: some View {
        switch draft.request.interaction {
        case let .choice(spec): choices(spec)
        case let .response(spec): response(spec)
        case let .artifact(spec): artifact(spec)
        case .unknown: Text("Update Meatbox to review this request.")
        default: EmptyView()
        }
    }

    @ViewBuilder private func choices(_ spec: ChoiceSpec) -> some View {
        let selected = draft.document.selectedChoiceId
        OptionsGroup(options: spec.options(selected: selected)) { id in
            draft.edit { $0.selectedChoiceId = id.sameBytes(selected) ? nil : id }
            UISelectionFeedbackGenerator().selectionChanged()
        }
        .disabled(!editable)
        .decisionBoundary(spec.noteRequired != true)
        OptionalAddonsSection(scopes: spec.optionalScopes) { scope in
            Binding(get: { draft.document.includes(scope) },
                    set: { included in draft.edit { $0.include(scope, included) } })
        }
        .disabled(!editable)
    }

    private func response(_ spec: ResponseSpec) -> some View {
        Group {
            SuggestedReplies(steps: spec.suggestedNextSteps ?? [], text: draft.replyText)
            UnifiedNoteField(text: draft.replyText, hint: spec.promptHint).decisionBoundary()
            if files != nil {
                draft.shelf(files: files)
            }
            if spec.allowWrapUp == true {
                Toggle("Wrap up", isOn: draft.flag("wrapUp")).frame(minHeight: 44)
            }
        }
        .disabled(!editable)
    }

    @ViewBuilder private func artifact(_ spec: ArtifactSpec) -> some View {
        Text(spec.whatChanged)
        if let summary = spec.sourceSummary {
            Text(summary).foregroundStyle(.secondary)
        }
    }
}
