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
        OptionsGroup(options: spec.options(selected: selected)) { index in
            let choice = spec.choices[index]
            draft.edit { $0.selectedChoiceId = choice.id.sameBytes(selected) ? nil : choice.id }
            UISelectionFeedbackGenerator().selectionChanged()
        }
        .disabled(!editable)
        ForEach(spec.choices, id: \.id) { choice in
            ForEach(choice.attachmentIds.compactMap { shown($0) }, id: \.id) { attachment in
                Text(choice.label).font(.headline)
                evidence(attachment, label: attachment.label ?? attachment.accessibleDescription)
            }
        }
        if spec.allowCustomResponse || !spec.optionalScopes.isEmpty {
            VStack(spacing: 0) {
                if spec.allowCustomResponse {
                    customResponse
                }
                ForEach(spec.optionalScopes.indices, id: \.self) { index in
                    let scope = spec.optionalScopes[index]
                    if spec.allowCustomResponse || index > 0 {
                        ReaderDivider()
                    }
                    Toggle(ReplyStrings.include(scope), isOn: draft.selected(scope))
                        .frame(minHeight: Appearance.target).padding(.vertical, 4)
                }
            }
            .padding(.horizontal, Appearance.inset)
            .optionSurface()
            .disabled(!editable)
        }
    }

    @ViewBuilder private var customResponse: some View {
        let response = draft.value("response")
        let prompt = Text(ReplyStrings.custom).foregroundColor(Appearance.detail)
        TextField(ReplyStrings.custom, text: Binding(get: { response.wrappedValue }, set: {
            response.wrappedValue = $0
            if draft.document.selectedChoiceId != nil {
                draft.edit { $0.selectedChoiceId = nil }
            }
        }), prompt: prompt, axis: .vertical)
            .textFieldStyle(.plain)
            .fixedSize(horizontal: false, vertical: true)
            .frame(minHeight: Appearance.target).padding(.vertical, 4)
        if editable, !draft.response.isBlank, draft.document.selectedChoiceId != nil {
            Button("Use custom response") { draft.edit { $0.selectedChoiceId = nil } }
        }
    }

    private func response(_ spec: ResponseSpec) -> some View {
        Group {
            ForEach(spec.suggestedNextSteps ?? [], id: \.self) { step in
                Button(step) { draft.value("response").wrappedValue = step }
                    .frame(minHeight: 44)
            }
            TextField(
                spec.promptHint ?? "Your response",
                text: draft.value("response"),
                axis: .vertical
            )
            .lineLimit(4...).draftField()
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
