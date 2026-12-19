import MeatboxCore
import SwiftUI

struct MacChoiceView: View {
    let editor: MacEditor
    let spec: ChoiceSpec

    var body: some View {
        let selected = editor.review.document.selectedChoiceId
        OptionsGroup(options: spec.options(selected: selected)) { id in
            editor.choose(id.sameBytes(selected) ? nil : id)
        }
        .decisionBoundary(spec.noteRequired != true)
        OptionalAddonsSection(scopes: spec.optionalScopes) { scope in
            Binding(get: { editor.review.document.includes(scope) },
                    set: { included in editor.edit { $0.include(scope, included) } })
        }
        UnifiedNoteField(text: editor.replyText, spec: spec)
            .decisionBoundary(spec.noteRequired == true)
        editor.shelf
    }
}

struct MacResponseView: View {
    let editor: MacEditor
    let spec: ResponseSpec

    var body: some View {
        let text = editor.replyText
        SuggestedReplies(steps: spec.suggestedNextSteps ?? [], text: text)
        UnifiedNoteField(text: text, hint: spec.promptHint).decisionBoundary()
        editor.shelf
        if spec.allowWrapUp == true {
            Toggle("Wrap up", isOn: editor.selections.wrapUp)
        }
    }
}
