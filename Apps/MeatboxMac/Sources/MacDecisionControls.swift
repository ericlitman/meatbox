import MeatboxCore
import SwiftUI

struct MacChoiceView: View {
    let editor: MacEditor
    let spec: ChoiceSpec

    var body: some View {
        let selected = editor.review.document.selectedChoiceId
        OptionsGroup(options: spec.options(selected: selected)) { index in
            let choice = spec.choices[index]
            editor.choose(choice.id.sameBytes(selected) ? nil : choice.id)
        }
        if spec.allowCustomResponse {
            TextField(ReplyStrings.custom, text: Binding(
                get: { editor.review.selections.custom },
                set: { value in editor.setCustom(value) }
            ), axis: .vertical)
        }
        ForEach(spec.optionalScopes, id: \.self) { scope in
            Toggle(ReplyStrings.include(scope), isOn: Binding(
                get: { editor.review.document.includes(scope) },
                set: { included in editor.edit { $0.include(scope, included) } }
            ))
        }
        if !editor.review.correcting {
            TextField("Private note", text: editor.field(\.generalNote).text, axis: .vertical)
        }
    }
}

struct MacResponseView: View {
    let editor: MacEditor
    let spec: ResponseSpec

    var body: some View {
        let text = editor.field(\.generalNote).text
        ForEach(spec.suggestedNextSteps ?? [], id: \.self) { step in
            Button(step) { text.wrappedValue = step }
        }
        TextField(spec.promptHint ?? "Response", text: text, axis: .vertical)
            .lineLimit(4...).textFieldStyle(.roundedBorder)
        if spec.allowWrapUp == true {
            Toggle("Wrap up", isOn: editor.selections.wrapUp)
        }
    }
}
