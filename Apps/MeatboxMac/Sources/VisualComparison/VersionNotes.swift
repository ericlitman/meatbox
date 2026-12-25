import MeatboxCore
import SwiftUI

struct VersionNotes: View {
    let review: VisualReview
    @Environment(\.palette) private var palette

    var body: some View {
        let exchanges = review.versions.shown?.exchanges ?? []
        ForEach(exchanges.indices, id: \.self) { index in
            VStack(alignment: .leading, spacing: 8) {
                let marks = exchanges[index].marks
                ForEach(marks.indices, id: \.self) { row(marks[$0]) }
                if let reply = exchanges[index].reply {
                    Text(reply)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func row(_ mark: ComparisonVersion.AnsweredMark) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(mark.number)").font(Appearance.section).monospacedDigit()
                .foregroundStyle(Color.meatbox)
            VStack(alignment: .leading, spacing: 2) {
                Text(mark.note).foregroundStyle(palette.detail)
                if let answer = mark.answer {
                    Text(answer)
                }
            }
        }
    }
}

struct EarlierVersionActions: View {
    let review: VisualReview
    let version: ComparisonVersion

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if review.acceptsMarks {
                Button("Go back to \(version.label)") {
                    review.outgoing = AskBackComposerModel(text: "Go back to \(version.label)",
                                                           goBackTo: version.revision)
                }
                .buttonStyle(ReaderButton(height: Appearance.target))
                .disabled(!review.editable)
            }
            Text("Approval covers \(review.versions.newestLabel)").font(Appearance.metadata)
        }
    }
}
