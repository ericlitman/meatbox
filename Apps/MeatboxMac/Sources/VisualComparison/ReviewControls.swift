import MeatboxCore
import SwiftUI

struct ManifestInspector: View {
    let review: VisualReview
    let onAskBack: () -> Void

    var body: some View {
        if let manifest = review.annotations.manifest {
            let all = Binding(get: { review.annotations.manifest?.showingAll == true },
                              set: { value in
                                  review.annotations.manifest?.showingAll = value
                                  review.show(pair: review.annotations.manifest?.visiblePairs.first)
                              })
            Picker("Review", selection: all) {
                Text("Exceptions").tag(false)
                Text("All pairs (\(manifest.pairs.count))").tag(true)
            }
            .pickerStyle(.segmented)
            if manifest.coverageStatus != .complete {
                let count = manifest.declaredItemCount.map { " of \($0)" } ?? ""
                Label("Incomplete coverage · \(manifest.pairs.count)\(count) pairs listed",
                      systemImage: "exclamationmark.triangle")
                Button("Ask back", action: onAskBack).disabled(!review.editable)
            } else if review.needsCoverage {
                ProgressView("Checking images")
            }
            if let pair = review.pair {
                pairControls(pair, manifest)
            } else {
                Text("No exceptions")
            }
        }
    }

    @ViewBuilder private func pairControls(
        _ pair: ComparisonPair, _ manifest: ComparisonManifestEngine
    ) -> some View {
        let flagged = manifest.isFlagged(pair.id)
        let pairs = review.pairOptions
        HStack {
            Picker("Pair", selection: Binding(get: { Data(pair.id.utf8) }, set: { key in
                review.show(pair: pairs.first { Data($0.id.utf8) == key })
            })) {
                ForEach(pairs.indices, id: \.self) { index in
                    let item = pairs[index]
                    let flag = manifest.isFlagged(item.id) ? "⚑ " : ""
                    Text("\(flag)\(item.name)").tag(Data(item.id.utf8))
                }
            }
            Spacer()
            Button {
                review.annotations.manifest?.toggleFlag(pair.id)
            } label: {
                Label(
                    flagged ? "Unflag" : "Flag frame",
                    systemImage: flagged ? "flag.fill" : "flag"
                )
            }
            .disabled(!review.editable)
        }
        if let summary = pair.exceptionSummary {
            Text(summary)
        }
        if !manifest.hasBothImages(pair) {
            Text("Missing comparison image").foregroundStyle(.orange)
        }
    }
}

struct ChoiceButton: View {
    let review: VisualReview
    let choice: Choice

    var body: some View {
        let chosen = review.annotations.isSelected(choice.id)
        VStack(alignment: .leading, spacing: 4) {
            Button {
                review.annotations.select(choice.id)
            } label: {
                Label("\(chosen ? "Chosen" : "Select") \(choice.label)",
                      systemImage: chosen ? "checkmark.circle.fill" : "circle")
            }
            .buttonStyle(.bordered)
            .tint(chosen ? Color(red: 0.52, green: 0.3, blue: 0.87) : .primary)
            .disabled(!review.editable || !review.canSelect(choice))
            if review.annotations.spec.recommendedChoiceId == choice.id {
                Text("Recommended").font(.caption.weight(.medium))
            }
            Text(choice.effect).fixedSize(horizontal: false, vertical: true)
            if let estimate = choice.nonBindingEstimate {
                let terms = [estimate.priceRange, estimate.timeEstimate, estimate.tradeoff]
                Text(terms.compactMap(\.self).joined(separator: " · "))
                    .foregroundStyle(.secondary)
            }
        }
    }
}

struct BaselineButton: View {
    let review: VisualReview

    var body: some View {
        let showing = review.baseline || review.viewedIndex == 0
        let title = showing ? "Show candidate" : "Show baseline"
        Button(title) { toggle() }
            .accessibilityAction(named: Text(title)) { toggle() }
    }

    private func toggle() {
        if review.viewedIndex == 0 {
            review.inspect(1)
        } else {
            review.toggleBaseline()
        }
    }
}

struct ZoomControls: View {
    @Bindable var review: VisualReview

    var body: some View {
        HStack {
            if review.frames.contains(where: { !$0.sources.isEmpty }) {
                Toggle("Pin", systemImage: "mappin", isOn: $review.annotating)
                    .toggleStyle(.button)
                    .disabled(!review.editable)
            }
            Stepper(
                "Zoom \(review.zoom.formatted())×",
                onIncrement: { review.zoom *= 2 },
                onDecrement: { review.zoomOut() }
            )
            Button("Reset") { review.reset() }
        }
    }
}

struct NoteEditor: View {
    let review: VisualReview
    let displayed: [VisualFrame]
    @FocusState private var editing: Bool

    var body: some View {
        if let editor = review.annotations.editor, review.edits(displayed) {
            HStack {
                TextField("Note", text: Binding(
                    get: { review.annotations.text(for: editor) },
                    set: { review.annotations.setNote($0) }
                ), axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .disabled(!review.editable)
                    .focused($editing)
                    .onAppear { editing = true }
                Button("Done") { review.annotations.endNoteEdit() }
            }
            .id(editor)
        }
    }
}

struct ReviewFooter: View {
    let review: VisualReview
    let request: DecisionRequest
    let onSend: (ChoiceAnswer) -> Void

    var body: some View {
        let stalePins = review.annotations.pins.filter { review.annotations.isStale($0) }
        ForEach(stalePins, id: \.number) { pin in
            Text("Previous image · Pin \(pin.number) \(pin.note ?? "")")
        }
        let staleNotes = review.annotations.candidateNotes.filter { review.annotations.isStale($0) }
        ForEach(staleNotes.indices, id: \.self) { index in
            let note = staleNotes[index]
            Text("Previous image · \(note.candidateId) · \(note.text)")
        }
        let scopes = review.annotations.spec.optionalScopes
        Group {
            ForEach(scopes.indices, id: \.self) { index in
                let scope = scopes[index]
                Toggle(scope, isOn: Binding(
                    get: { review.annotations.includesScope(scope) },
                    set: { review.annotations.setScope(scope, enabled: $0) }
                ))
            }
            if review.annotations.spec.allowCustomResponse {
                TextField("Other response", text: Binding(
                    get: { review.annotations.customResponse },
                    set: { review.annotations.setCustomResponse($0) }
                ), axis: .vertical)
                    .textFieldStyle(.roundedBorder)
            }
            let updating = request.revision.state == .answered
            let answer = review.answer.map(AnswerPayload.choice)
            Button(updating ? request.updateTitle(answer) : "Send") {
                if review.editable, let answer = review.answer {
                    onSend(answer)
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(answer == nil || (updating && !request.changesAnswer(answer)))
        }
        .disabled(!review.editable)
    }
}
