import MeatboxCore
import SwiftUI

struct PlatformComparison: View {
    let review: VisualReview
    var availablePairHeight: CGFloat?
    @State private var width: CGFloat = 0

    var body: some View {
        if let frame = review.displayedFrame {
            comparison(frame)
        }
    }

    private func comparison(_ frame: VisualFrame) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if review.isBeforeAfter, let summary = review.pair?.exceptionSummary {
                    Text(summary).lineLimit(2)
                } else if !review.isBeforeAfter, review.frames.count > 1 {
                    CompareButton(review: review)
                }
                Spacer(minLength: 0)
                CanvasTools(review: review)
            }
            let size = ComparisonLayout.pairImageSize(
                containerWidth: width, aspectRatio: review.pairAspectRatio,
                availableHeight: nil, phone: true
            )
            if review.isBeforeAfter {
                ComparisonCanvas(review: review, frame: frame,
                                 fixedSize: CGSize(width: size.width, height: size.height),
                                 inset: 0, showFrameLabel: false,
                                 onFlip: { review.flipPairSide() })
            } else {
                ComparisonCanvas(review: review, frame: frame)
                    .modifier(CanvasGestures(review: review))
            }
            if review.isBeforeAfter {
                BeforeAfterSwitch(review: review)
            } else if review.frames.count > 1 {
                Alternatives(review: review)
            }
            FrameChoices(review: review, frame: frame, showChoices: !review.isBeforeAfter)
            NoteEditor(review: review, displayed: [frame])
        }
        .task(id: review.rasters(review.flipFrames)) {
            if !review.inspecting {
                await review.prepare(review.flipFrames)
            }
        }
        .inspection(review)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }
}
