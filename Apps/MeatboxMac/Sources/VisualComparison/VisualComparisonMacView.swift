import MeatboxCore
import SwiftUI

struct PlatformComparison: View {
    @Bindable var review: VisualReview
    @State private var width: CGFloat = 0
    @FocusState private var focused: Bool

    private var automatic: Bool {
        ComparisonLayout.columns(count: review.frames.count, width: width) == 1
    }

    private var flipping: Bool {
        automatic || review.flipInPlace
    }

    private var visibleFrames: [VisualFrame] {
        flipping ? review.flipFrames : review.frames
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 16) {
                    navigation
                    tools
                }.fixedSize()
                VStack(alignment: .leading, spacing: 16) {
                    navigation
                    tools
                }
            }
            .frame(maxWidth: .infinity, alignment: flipping ? .center : .leading)
            if flipping {
                let frame = review.frames[review.displayedIndex]
                ComparisonCanvas(review: review, frame: frame)
                    .frame(maxWidth: previewWidth(frame))
                    .frame(maxWidth: .infinity)
                    .focusable()
                    .focused($focused)
                    .onKeyPress(.space, phases: [.down, .up, .repeat]) { press in
                        review.peek(press.phase != .up)
                        return .handled
                    }
                    .onChange(of: focused) {
                        if !focused {
                            review.peek(false)
                        }
                    }
                VStack(alignment: .leading, spacing: 6) {
                    if review.frames.count > 1 {
                        Alternatives(review: review)
                    }
                    FrameChoices(review: review, frame: frame)
                }.frame(maxWidth: max(previewWidth(frame), 360)).frame(maxWidth: .infinity)
                NoteEditor(review: review, displayed: [frame])
            } else {
                HStack(alignment: .top, spacing: ComparisonLayout.spacing) {
                    ForEach(review.frames.indices, id: \.self) { index in
                        ComparisonCard(review: review, frame: review.frames[index])
                    }
                }
                NoteEditor(review: review, displayed: review.frames)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .inspection(review)
        .task(id: review.inspecting ? [] : visibleFrames) {
            if !review.inspecting {
                await review.prepare(visibleFrames)
            }
        }
        .onChange(of: flipping) {
            review.annotations.endNoteEdit()
            review.peek(false)
            review.baseline = false
        }
    }

    @Environment(\.readerHeight) private var available

    private func previewWidth(_ frame: VisualFrame) -> CGFloat {
        guard let image = review.image(for: frame) else { return .infinity }
        let ratio = image.sourceSize.width / image.sourceSize.height
        return (Appearance.comparisonHeight(available) - 16) * ratio + 16
    }

    @ViewBuilder private var navigation: some View {
        if review.frames.count > 1 {
            CompareButton(review: review, sideBySide: !flipping)
        }
    }

    private var tools: some View {
        HStack(spacing: 16) {
            ZoomControls(review: review, canSwitchLayout: !automatic && review.frames.count > 1)
            HStack(spacing: 8) { CanvasTools(review: review) }
        }
    }
}

private struct ComparisonCard: View {
    let review: VisualReview
    let frame: VisualFrame
    @Environment(\.palette) private var palette
    @Environment(\.displayScale) private var scale
    @State private var hover = false

    var body: some View {
        let chosen = review.chosen(frame)
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            let comparing = review.peeking || review.baseline
            let displayed = comparing ? review.frames.first ?? frame : frame
            ComparisonCanvas(review: review, frame: displayed, framed: false)
                .allowsHitTesting(!comparing)
            FrameChoices(review: review, frame: frame)
                .padding(.horizontal, 8).disabled(comparing)
        }
        .padding(.bottom, 8)
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .background(hover ? palette.hover : palette.well, in: shape)
        .overlay {
            shape.strokeBorder(chosen ? Color.meatbox : palette.separator,
                               lineWidth: chosen ? 2 : 1 / scale).allowsHitTesting(false)
        }
        .onHover { hover = $0 }
    }
}
