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
        let choices = spec.orderedChoices
        ForEach(choices.indices, id: \.self) { index in
            let choice = choices[index]
            ForEach(choice.attachmentIds.compactMap { shown($0) }, id: \.id) { attachment in
                Text(choice.label).font(.headline)
                evidence(attachment, label: attachment.label ?? attachment.accessibleDescription)
            }
        }
        OptionalAddonsSection(scopes: spec.optionalScopes) { scope in
            Binding(get: { draft.document.includes(scope) },
                    set: { included in draft.edit { $0.include(scope, included) } })
        }
        .disabled(!editable)
    }

    private func response(_ spec: ResponseSpec) -> some View {
        Group {
            ForEach(spec.suggestedNextSteps ?? [], id: \.self) { step in
                Button(step) { draft.replyText.wrappedValue = step }
                    .frame(minHeight: 44)
            }
            UnifiedNoteField(text: draft.replyText, hint: spec.promptHint)
            draft.shelf(files: files)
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

    @ViewBuilder private func evidence(_ attachment: Attachment, label: String) -> some View {
        IOSAttachmentView(attachment: attachment, files: files, label: label)
        if let transcript = shown(attachment.transcriptAttachmentId) {
            IOSAttachmentView(attachment: transcript, files: files, label: "\(label) transcript")
        }
    }

    private func shown(_ id: AttachmentId?) -> Attachment? {
        let blind = draft.request.blinded
        return draft.request.evidence.attachments.first { $0.id == id && (!blind || $0.blindSafe) }
    }
}

extension View {
    func draftField() -> some View {
        textFieldStyle(.plain)
            .fixedSize(horizontal: false, vertical: true)
            .padding(12)
            .frame(minHeight: 44)
            .background(
                Color(uiColor: .secondarySystemBackground),
                in: RoundedRectangle(cornerRadius: 12)
            )
    }
}
