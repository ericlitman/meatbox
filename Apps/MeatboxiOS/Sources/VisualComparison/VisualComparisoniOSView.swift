import MeatboxCore
import SwiftUI

typealias VisualComparisoniOSView = ComparisonReview

struct PlatformComparison: View {
    let review: VisualReview
    @GestureState private var holding = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            content
        }
        .task(id: review.flipFrames) { await review.prepare(review.flipFrames) }
    }

    @ViewBuilder private var content: some View {
        if review.frames.count > 1 {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 108))]) {
                ForEach(review.frames.indices, id: \.self) { index in
                    Button {
                        review.inspect(index)
                    } label: {
                        Label(review.frames[index].label,
                              systemImage: review.displayedIndex == index ? "eye.fill" : "eye")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                }
            }
            HStack {
                BaselineButton(review: review)
                    .frame(minHeight: 44)
                Spacer()
                Text("Hold for baseline")
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0).updating($holding) { _, state, _ in
                        state = true
                    })
                    .onChange(of: holding) { review.peek(holding) }
                    .accessibilityHidden(true)
            }
        }
        let frame = review.frames[review.displayedIndex]
        ComparisonCanvas(review: review, frame: frame)
            .frame(maxWidth: .infinity)
        FrameChoices(review: review, frame: frame)
        NoteEditor(review: review, displayed: [frame])
        let framedChoice = frame.sources.contains { review.annotations.isSelected($0.candidateId) }
        if let chosen = review.annotations.selectedChoice, !framedChoice {
            Label("Chosen \(chosen.label)", systemImage: "checkmark.circle.fill")
                .foregroundStyle(Color(red: 0.52, green: 0.3, blue: 0.87))
        }
    }
}
