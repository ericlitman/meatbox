import MeatboxCore
import SwiftUI

struct SubsetSelectionView: View {
    let request: DecisionRequest
    let spec: SubsetSpec
    @Binding var selected: Set<String>
    let writable: Bool
    let recheck: (SubsetAnswer) -> Void
    var offer: (AnswerPayload?) -> Void = { _ in }

    private var calculation: SubsetCalculationEngine? {
        try? SubsetCalculationEngine(spec, selected: selected, now: Date())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Measured \(spec.measurementTime.date.inboxTimestamp)")
                    .font(Appearance.metadata)
                    .monospacedDigit()
                Text("Baseline \(value(spec.baseline)) · Target \(value(spec.target))")
                if let note = spec.sharedBlocksNote {
                    Text(verbatim: note)
                }
                ForEach(spec.exclusions ?? [], id: \.self) { exclusion in
                    Text("Excluded · \(exclusion)")
                }
            }
            .insetOptionSurface()
            ForEach(spec.items, id: \.id) { item in
                Toggle(isOn: selection(item.id)) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: item.paths.joined(separator: "\n")).font(Appearance.section)
                        Text("Estimated gain · \(value(item.estimatedGain))")
                        Text("Survives · \(item.survives)")
                        Text("Recovery · \(item.recovery)")
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    #if os(macOS)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    #endif
                }
                #if os(macOS)
                .toggleStyle(.switch)
                #endif
                .insetOptionSurface().disabled(!writable)
            }
            if let result = calculation {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Projected free space").font(Appearance.metadata)
                        .foregroundStyle(Appearance.detail)
                    Text(verbatim: result.projection).font(Appearance.question)
                    let limit = spec.maximumIsUpperBound ? "Up to" : "Estimated"
                    Text(selected.isEmpty ? "Select an item to estimate gain" :
                        "\(limit) \(result.gain) \(spec.baseline.unit) gain")
                    Text(result.reachesTarget ? "Target within estimate" : "Below target")
                    if result.isStale {
                        Label("Measurements may have changed", systemImage: "clock")
                    }
                }
                .insetOptionSurface()
                let updating = request.revision.state == .answered
                Button(updating ? "Update answer" : "Recheck selection") {
                    recheck(result.answer)
                }
                .buttonStyle(ReaderButton(primary: true))
                .disabled(!writable ||
                    (updating && !request.changesAnswer(.subset(result.answer))))
            } else {
                Text("Invalid measurements or selection")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .font(Appearance.effect)
        .onChange(
            of: writable ? calculation.map { AnswerPayload.subset($0.answer) } : nil,
            initial: true
        ) {
            offer($1)
        }
    }

    private func value(_ quantity: MeasuredQuantity) -> String {
        quantity.value.stringValue + " " + quantity.unit
    }

    private func selection(_ id: String) -> Binding<Bool> {
        Binding(get: { selected.contains(id) }, set: { enabled in
            guard writable else { return }
            if enabled {
                selected.insert(id)
            } else {
                selected.remove(id)
            }
        })
    }
}
