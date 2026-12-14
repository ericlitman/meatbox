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
        case let .permission(spec): PermissionTerms(spec: spec, revision: draft.request.revision)
        case let .subset(spec): subset(spec)
        case let .rank(spec): ranking(spec)
        case let .rate(spec): ratings(spec)
        case let .buildCheck(spec): checks(spec)
        case .unknown: Text("Update Meatbox to review this request.")
        }
    }

    @ViewBuilder private func choices(_ spec: ChoiceSpec) -> some View {
        let pairs = spec.comparisonManifest?.pairs ?? []
        let paired = pairs.flatMap(\.attachmentIds)
        ForEach(Array(pairs.enumerated()), id: \.element.id) {
            comparison($0.element, at: $0.offset)
        }
        ForEach(spec.choices, id: \.id) { choice in
            let chosen = draft.document.selectedChoiceId == choice.id
            Button {
                draft.edit { $0.selectedChoiceId = chosen ? nil : choice.id }
            } label: {
                card(choice, chosen: chosen, recommended: choice.id == spec.recommendedChoiceId,
                     pairs: roles(choice.attachmentIds, in: pairs))
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(chosen ? .isSelected : [])
            .disabled(!editable)
            let unpaired = choice.attachmentIds.filter { !paired.contains($0) }
            ForEach(unpaired.compactMap { shown($0) }, id: \.id) { attachment in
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

    private func pairTitle(_ pair: ComparisonPair, at index: Int) -> String {
        pair.name.isEmpty ? "Pair \(index + 1)" : "Pair \(index + 1) · \(pair.name)"
    }

    @ViewBuilder private func comparison(_ pair: ComparisonPair, at index: Int) -> some View {
        Text(pairTitle(pair, at: index)).font(.headline)
        if pair.isException {
            Label(pair.exceptionSummary ?? "Exception", systemImage: "exclamationmark.triangle")
        }
        let roles = [("Before", pair.beforeAttachmentId), ("After", pair.afterAttachmentId)]
        ForEach(roles, id: \.0) { role, id in
            if let attachment = shown(id) {
                Text(role).font(.subheadline.weight(.medium))
                evidence(attachment, label: "\(pairTitle(pair, at: index)) · \(role)")
            }
        }
    }

    private func roles(_ ids: [AttachmentId], in pairs: [ComparisonPair]) -> [String] {
        ids.flatMap { id in
            pairs.enumerated().flatMap { index, pair in
                [("Before", pair.beforeAttachmentId), ("After", pair.afterAttachmentId)]
                    .filter { $0.1 == id }
                    .map { "\(pairTitle(pair, at: index)) · \($0.0)" }
            }
        }
    }

    private func card(
        _ choice: Choice, chosen: Bool, recommended: Bool, pairs: [String]
    ) -> some View {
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
                ForEach(pairs, id: \.self) { role in
                    Label(role, systemImage: "rectangle.split.2x1")
                        .font(.subheadline.weight(.medium))
                }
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

    @ViewBuilder private func subset(_ spec: SubsetSpec) -> some View {
        Text(spec.measurementTime.instant.formatted()).foregroundStyle(.secondary)
        Text("Baseline \(spec.baseline.display) · Target \(spec.target.display)")
        Text("Maximum gain \(spec.maximumGain.display)").font(.headline)
        if let note = spec.sharedBlocksNote {
            Text(note)
        }
        ForEach(spec.exclusions ?? [], id: \.self) { Text("Excluded · \($0)") }
        ForEach(spec.items, id: \.id) { item in
            Divider()
            Toggle("Recheck \(item.estimatedGain.display)", isOn: draft.selected(item.id))
                .frame(minHeight: 44)
                .disabled(!editable)
            ForEach(item.paths, id: \.self) { Text($0).font(.body.monospaced()) }
            Text("Kept · \(item.survives)")
            Text("Recovery · \(item.recovery)")
        }
    }

    @ViewBuilder func sample(_ item: StudyItem, label: String) -> some View {
        if let attachment = shown(item.attachmentId) {
            evidence(attachment, label: label)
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

    func option(_ label: String, _ key: String, _ selection: Binding<String>) -> some View {
        let selected = selection.wrappedValue == key
        return Button {
            selection.wrappedValue = selected ? "" : key
        } label: {
            Label(label, systemImage: selected ? "checkmark.circle.fill" : "circle")
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

extension IOSDecisionControlsView {
    @ViewBuilder func ranking(_ spec: RankSpec) -> some View {
        ForEach(spec.sets.indices, id: \.self) { index in
            let set = spec.sets[index]
            let order = draft.order(set)
            let picks = draft.picks(set)
            let tie = draft.tie(set)
            let broken = draft.broken(set)
            let picking = !tie.wrappedValue && !broken.wrappedValue
            Text("Set \(index + 1)").font(.headline)
            Group {
                if spec.allowNoPreference {
                    Toggle("No preference", isOn: tie).frame(minHeight: 44)
                }
                if spec.permittedExceptions.contains("broken") {
                    Toggle("Broken", isOn: broken).frame(minHeight: 44)
                    if broken.wrappedValue {
                        TextField("Reason", text: draft.value("reason:\(set.id)"), axis: .vertical)
                            .draftField()
                    }
                }
            }
            .disabled(!editable)
            if editable, picking, order.count < set.variants.count {
                Text(picks.isEmpty ? "Choose your favorite" :
                    set.variants.count == 3 ? "Choose last" : "Choose next")
            }
            ForEach(set.variants.indices, id: \.self) { offset in
                let item = set.variants[offset]
                let label = spec.blind ? "Sample \(offset + 1)" : item.displayLabel
                if picking {
                    let place = order.firstIndex(of: item.id)
                    Button { draft.pick(item, in: set) } label: {
                        Text(place.map { "\($0 + 1). \(label)" } ?? label)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    }
                    .buttonStyle(.bordered)
                    .disabled(!editable || place != nil)
                } else {
                    Text(label).font(.subheadline.weight(.semibold))
                }
                sample(item, label: label)
            }
            if editable, picking, !picks.isEmpty {
                Button("Undo last pick") { draft.pick(nil, in: set) }.frame(minHeight: 44)
            }
            Divider()
        }
        earlyStop(spec.completion)
    }

    @ViewBuilder func ratings(_ spec: RateSpec) -> some View {
        ForEach(spec.items.indices, id: \.self) { index in
            let item = spec.items[index]
            let selection = draft.rating(item)
            let label = spec.blind ? "Sample \(index + 1)" : item.displayLabel
            Text(label).font(.headline)
            sample(item, label: label)
            Group {
                ForEach(spec.scale, id: \.id) { score in
                    option("\(score.label) · \(score.meaning)", "#\(score.id)", selection)
                }
                if spec.allowNegativeSkip {
                    option("Skip as negative", "skip", selection)
                }
                if spec.permittedExceptions.contains("broken") {
                    option("Broken", "broken", selection)
                    if selection.wrappedValue == "broken" {
                        TextField("Reason", text: draft.value("reason:\(item.id)",
                                                              digest: item.attachmentDigest),
                                  axis: .vertical)
                    }
                }
            }
            .disabled(!editable)
            Divider()
        }
        earlyStop(spec.completion)
    }

    @ViewBuilder func earlyStop(_ completion: Completion) -> some View {
        if completion == .allowEarlyStop {
            Group {
                Toggle("Stop early", isOn: draft.flag("earlyStop")).frame(minHeight: 44)
                if draft.flag("earlyStop").wrappedValue {
                    TextField("Feedback", text: draft.value("feedback"), axis: .vertical)
                        .draftField()
                }
            }
            .disabled(!editable)
        }
    }

    @ViewBuilder func checks(_ spec: BuildCheckSpec) -> some View {
        Text("Required build \(spec.requiredBuild)").font(.headline)
        if let link = spec.appLink {
            Link("Open build", destination: link).frame(minHeight: 44)
        }
        if let previous = spec.previousLaterFromBuild {
            Text("Deferred from build \(previous)")
        }
        Group {
            TextField("Build tested", text: draft.value("observedBuild"), axis: .vertical)
                .draftField().frame(minHeight: 44)
            ForEach(spec.checks, id: \.id) { check in
                let status = draft.value("check:\(check.id)")
                Text(check.label).font(.headline)
                option("Pass", "pass", status)
                option("Fail", "fail", status)
                option("Later", "later", status)
                TextField("Check note", text: draft.value("note:\(check.id)"), axis: .vertical)
                    .draftField()
                Divider()
            }
            let disposition = draft.value("disposition")
            Text("Verdict").font(.headline)
            option("Approve build", "approved", disposition)
            option("Reject build", "rejected", disposition)
            option("Needs changes", "needsChanges", disposition)
            option("Later", "later", disposition)
        }
        .disabled(!editable)
    }
}

private extension MeasuredQuantity {
    var display: String {
        "\(value.stringValue) \(unit)"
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
