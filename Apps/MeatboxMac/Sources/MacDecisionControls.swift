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
                editor.draft.selectedChoiceId.wrappedValue = selected ? nil : option.id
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
            TextField("Custom response", text: Binding(get: { editor.review.selections.custom },
                                                       set: { value in
                                                           editor.selections.custom
                                                               .wrappedValue = value
                                                           editor.draft.selectedChoiceId
                                                               .wrappedValue = nil
                                                       }), axis: .vertical)
        }
        ForEach(spec.optionalScopes, id: \.self) { scope in
            Toggle(
                scope,
                isOn: Binding(get: { editor.review.document.scopeExtensions.contains(scope) },
                              set: { included in
                                  var scopes = editor.review.document.scopeExtensions
                                      .filter { $0 != scope }
                                  if included {
                                      scopes.append(scope)
                                  }
                                  editor.draft.scopeExtensions.wrappedValue = scopes
                              })
            )
        }
        TextField("Private note", text: editor.draft.generalNote.text, axis: .vertical)
    }
}

struct MacResponseView: View {
    let editor: MacEditor
    let spec: ResponseSpec

    var body: some View {
        let text = editor.draft.generalNote.text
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

struct MacPermissionTerms: View {
    let spec: PermissionSpec

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(spec.action).font(.headline)
            LabeledContent("Payer", value: spec.payer)
            LabeledContent("Vendor", value: spec.vendor)
            LabeledContent("Executor", value: spec.executorId)
            LabeledContent("Quantity", value: "\(spec.quantity) × \(spec.unit)")
            LabeledContent("Per item", value: spec.perItemCap?.display ?? "No separate cap")
            LabeledContent("Total cap", value: spec.totalCap.display).fontWeight(.semibold)
            LabeledContent("Fees", value: spec.feesIncluded ? "Included" : "Excluded")
            LabeledContent("Maximum retries", value: String(spec.maxRetries))
            LabeledContent("If declined", value: spec.refusalOutcome)
            Divider()
            Text("Batch \(spec.batchId) · revision \(spec.batchRevision)").font(.headline)
            Text(spec.batchDigest.stringValue).font(.caption.monospaced())
            Text("Inputs").font(.headline)
            ForEach(spec.immutableInputs.indices, id: \.self) { index in
                Text(spec.immutableInputs[index].stringValue).font(.caption.monospaced())
            }
        }.monospacedDigit().textSelection(.enabled)
    }
}

private extension MeasuredQuantity {
    var display: String {
        "\(value.stringValue) \(unit)"
    }
}

struct MacSubsetView: View {
    let editor: MacEditor
    let spec: SubsetSpec

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            LabeledContent("As of", value: spec.measurementTime.local)
            LabeledContent("Baseline", value: spec.baseline.display)
            LabeledContent("Target", value: spec.target.display)
            LabeledContent(spec.maximumIsUpperBound ? "Gain at most" : "Maximum gain",
                           value: spec.maximumGain.display)
            if let note = spec.sharedBlocksNote {
                Text(note).foregroundStyle(.secondary)
            }
            ForEach(spec.exclusions ?? [], id: \.self) { Text("Excluded · \($0)") }
        }.monospacedDigit()
        ForEach(spec.items, id: \.id) { item in
            Divider()
            Toggle("Recheck · \(item.estimatedGain.display)",
                   isOn: editor.selections.subset.contains(item.id)).font(.headline)
            Text(item.paths.joined(separator: "\n")).font(.body.monospaced())
                .textSelection(.enabled)
            LabeledContent("Survives", value: item.survives)
            LabeledContent("Recovery", value: item.recovery)
        }
    }
}

struct MacBuildView: View {
    let editor: MacEditor
    let spec: BuildCheckSpec

    var body: some View {
        LabeledContent("Required build", value: spec.requiredBuild)
        if let previous = spec.previousLaterFromBuild {
            Text("Deferred from \(previous)")
        }
        TextField("Observed build", text: editor.selections.observedBuild)
        ForEach(spec.checks, id: \.id) { check in
            VStack(alignment: .leading) {
                Text(check.label).font(.headline)
                Picker(
                    check.label,
                    selection: editor.selections.checks[check.id].or(.untouched)
                ) {
                    Text("Untouched").tag(CheckStatus.untouched)
                    Text("Pass").tag(CheckStatus.pass)
                    Text("Fail").tag(CheckStatus.fail)
                    Text("Later").tag(CheckStatus.later)
                }.pickerStyle(.segmented).labelsHidden()
                TextField("Note", text: editor.selections.notes[check.id].text, axis: .vertical)
            }
        }
        Picker("Result", selection: editor.selections.disposition) {
            Text("Choose").tag(Disposition?.none)
            Text("Approve").tag(Disposition.approved)
            Text("Reject").tag(Disposition.rejected)
            Text("Needs changes").tag(Disposition.needsChanges)
            Text("Later").tag(Disposition.later)
        }
    }
}
