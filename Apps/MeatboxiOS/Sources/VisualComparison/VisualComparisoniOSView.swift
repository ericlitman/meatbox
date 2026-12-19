import MeatboxCore
import SwiftUI

struct PlatformComparison: View {
    let review: VisualReview

    var body: some View {
        if let frame = review.displayedFrame {
            comparison(frame)
        }
    }

    private func comparison(_ frame: VisualFrame) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if review.frames.count > 1 {
                    CompareButton(review: review)
                }
                Spacer(minLength: 0)
                CanvasTools(review: review)
            }
            ComparisonCanvas(review: review, frame: frame)
                .modifier(CanvasGestures(review: review))
            if review.frames.count > 1 {
                Alternatives(review: review)
            }
            FrameChoices(review: review, frame: frame)
            NoteEditor(review: review, displayed: [frame])
        }
        .task(id: review.rasters(review.flipFrames)) {
            if !review.inspecting {
                await review.prepare(review.flipFrames)
            }
        }
        .inspection(review)
    }
}
