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
            if review.isBeforeAfter, let summary = review.pair?.exceptionSummary {
                Text(summary).fixedSize(horizontal: false, vertical: true)
            }
            toolsRow
            let size = ComparisonLayout.pairImageSize(
                containerWidth: width, aspectRatio: review.pairAspectRatio,
                availableHeight: nil, phone: true
            )
            if review.isPairFlipMode {
                ComparisonCanvas(review: review, frame: frame,
                                 fixedSize: CGSize(width: size.width, height: size.height),
                                 inset: 0, showFrameLabel: false, allowDoubleTap: false,
                                 onFlip: { review.flipPairSide() })
            } else {
                ComparisonCanvas(review: review, frame: frame,
                                 onOpen: { review.open(review.displayedIndex) })
                    .modifier(AlternativeSwipeGesture(review: review))
            }
            if review.isPairFlipMode {
                BeforeAfterSwitch(review: review)
            } else if review.frames.count > 1 {
                Alternatives(review: review)
            }
            FrameChoices(review: review, frame: frame, showChoices: !review.isBeforeAfter)
            if !review.inspecting {
                VersionNotes(review: review)
                NoteEditor(review: review, displayed: [frame])
                MarkList(review: review)
                SendMarks(review: review)
            }
        }
        .task(id: review.rasters(review.flipFrames)) {
            if !review.inspecting {
                await review.prepare(review.flipFrames)
            }
        }
        .inspection(review)
        .onGeometryChange(for: CGFloat.self) { $0.size.width.rounded(.down) } action: { width = $0 }
    }

    @ViewBuilder private var toolsRow: some View {
        if !review.isPairFlipMode, review.frames.count > 1 {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    CompareButton(review: review).fixedSize()
                    Spacer(minLength: 0)
                    CanvasTools(review: review)
                }
                VStack(alignment: .leading, spacing: 8) {
                    CompareButton(review: review)
                    canvasTools
                }
            }
        } else {
            canvasTools
        }
    }

    private var canvasTools: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                CanvasTools(review: review)
            }
            VStack(alignment: .trailing, spacing: 8) {
                CanvasTools(review: review)
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}
