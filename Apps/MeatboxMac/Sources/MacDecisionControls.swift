import MeatboxCore
import SwiftUI

struct MacChoiceView: View {
    let editor: MacEditor
    let spec: ChoiceSpec
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        ForEach(spec.choices, id: \.id) { option in
            let selected = editor.review.document.selectedChoiceId == option.id
            Button {
                editor.choose(selected ? nil : option.id)
            } label: {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(selected ? Color.meatbox : .secondary)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(option.label).font(.headline)
                        if spec.recommendedChoiceId == option.id {
                            Text("Recommended").font(.caption.weight(.medium))
                                .padding(.horizontal, 7).padding(.vertical, 3)
                                .background(.quaternary, in: Capsule())
                        }
                        Text(option.effect)
                        if let estimate = option.nonBindingEstimate {
                            let parts = [
                                estimate.priceRange,
                                estimate.timeEstimate,
                                estimate.tradeoff,
                            ]
                            Text(parts.compactMap(\.self).joined(separator: " · "))
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .padding(14)
                .background(Color.meatbox.opacity(selected ? 0.12 : 0), in: .rect(cornerRadius: 12))
                .overlay {
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(selected ? Color.meatbox : Color(nsColor: .separatorColor),
                                      lineWidth: selected || contrast == .increased ? 2 : 1)
                }
                .contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
        }
        if spec.allowCustomResponse {
            TextField("Custom response", text: Binding(
                get: { editor.review.selections.custom },
                set: { value in editor.setCustom(value) }
            ), axis: .vertical)
        }
        ForEach(spec.optionalScopes, id: \.self) { scope in
            Toggle(scope, isOn: Binding(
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
