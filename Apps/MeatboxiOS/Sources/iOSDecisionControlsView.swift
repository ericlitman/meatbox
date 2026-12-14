import MeatboxCore
import SwiftUI

struct IOSDecisionControlsView: View {
    let draft: ReaderDraft
    let files: AttachmentStore?
    let editable: Bool
    @Environment(\.dynamicTypeSize) private var size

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
        ForEach(spec.choices, id: \.id) { choice in
            let chosen = draft.document.selectedChoiceId == choice.id
            Button {
                draft.edit { $0.selectedChoiceId = chosen ? nil : choice.id }
            } label: {
                card(choice, chosen: chosen, recommended: choice.id == spec.recommendedChoiceId)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(chosen ? .isSelected : [])
            .disabled(!editable)
            ForEach(choice.attachmentIds.compactMap { shown($0) }, id: \.id) { attachment in
                evidence(attachment, label: attachment.label ?? attachment.accessibleDescription)
            }
        }
        if spec.allowCustomResponse {
            customResponse
        }
        ForEach(spec.optionalScopes, id: \.self) { scope in
            Toggle("Also include \(scope)", isOn: draft.selected(scope)).frame(minHeight: 44)
                .disabled(!editable)
        }
    }

    private func card(_ choice: Choice, chosen: Bool, recommended: Bool) -> some View {
        let layout = size.isAccessibilitySize ?
            AnyLayout(VStackLayout(alignment: .leading)) :
            AnyLayout(HStackLayout(alignment: .top, spacing: 12))
        return layout {
            Image(systemName: chosen ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(chosen ? Color.accentColor : .secondary)
            VStack(alignment: .leading, spacing: 6) {
                Text(choice.label).font(.headline)
                if recommended {
                    Text("Recommended")
                        .font(.caption.bold())
                        .padding(.horizontal, 9).padding(.vertical, 4)
                        .background(
                            .tint.opacity(0.12),
                            in: RoundedRectangle(cornerRadius: 12)
                        )
                }
                Text(choice.effect)
                if let estimate = choice.nonBindingEstimate {
                    let terms = [estimate.priceRange, estimate.timeEstimate,
                                 estimate.tradeoff].compactMap(\.self)
                    Text("Estimate · \(terms.joined(separator: " · "))")
                        .font(.subheadline).monospacedDigit()
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(Color(uiColor: .secondarySystemBackground),
                    in: RoundedRectangle(cornerRadius: 16))
        .overlay {
            if chosen {
                RoundedRectangle(cornerRadius: 16).stroke(.tint, lineWidth: 2)
            }
        }
    }

    @ViewBuilder private var customResponse: some View {
        let response = draft.value("response")
        TextField("Custom reply", text: Binding(get: { response.wrappedValue }, set: {
            response.wrappedValue = $0
            if draft.document.selectedChoiceId != nil {
                draft.edit { $0.selectedChoiceId = nil }
            }
        }), axis: .vertical)
            .draftField()
            .frame(minHeight: 44)
            .disabled(!editable)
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
