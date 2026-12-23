import MeatboxCore
import SwiftUI

struct PlatformComparison: View {
    @Bindable var review: VisualReview
    var availablePairHeight: CGFloat?
    @State private var width: CGFloat = 0
    @State private var hovered: Int?
    @FocusState private var focused: Bool
    @Environment(\.palette) private var palette
    @Environment(\.displayScale) private var scale
    @Environment(\.heavyAttachmentsReady) private var heavyAttachmentsReady

    private var automatic: Bool {
        ComparisonLayout.columns(count: review.frames.count, width: width) == 1
    }

    private var flipping: Bool {
        automatic || review.flipInPlace
    }

    private var visibleFrames: [VisualFrame] {
        flipping ? review.flipFrames : review.frames
    }

    private var rasters: VisualReview.Rasters {
        review.rasters(review.inspecting ? [] : visibleFrames)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !review.isBeforeAfter {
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
            }
            if flipping, let frame = review.displayedFrame {
                if review.isBeforeAfter, let pair = review.pair {
                    if let summary = pair.exceptionSummary {
                        Text(summary)
                    }
                    HStack {
                        BeforeAfterSwitch(review: review)
                        ZoomControls(review: review, canSwitchLayout: !automatic)
                        CanvasTools(review: review)
                    }
                }
                let pairSize = ComparisonLayout.pairImageSize(
                    containerWidth: width, aspectRatio: review.pairAspectRatio,
                    availableHeight: availablePairHeight.map(Double.init), phone: false
                )
                ComparisonCanvas(review: review, frame: frame,
                                 fixedSize: review.isBeforeAfter
                                     ? CGSize(width: pairSize.width, height: pairSize.height) : nil,
                                 inset: review.isBeforeAfter ? 0 : 8,
                                 showFrameLabel: !review.isBeforeAfter,
                                 onFlip: review.isBeforeAfter ? { review.flipPairSide() } : nil)
                    .frame(maxWidth: review.isBeforeAfter ? pairSize.width : previewWidth(frame))
                    .frame(maxWidth: .infinity)
                    .background {
                        if review.isBeforeAfter {
                            GeometryReader { proxy in
                                Color.clear.preference(key: PairBudgetMeasurements.self,
                                                       value: .init(imageHeight: proxy.size.height))
                            }
                        }
                    }
                    .focusable()
                    .focused($focused)
                    .onKeyPress(.space, phases: [.down, .up, .repeat]) { press in
                        if review.isBeforeAfter {
                            if press.phase == .down {
                                review.flipPairSide()
                            }
                        } else {
                            review.peek(press.phase != .up)
                        }
                        return .handled
                    }
                    .onChange(of: focused) {
                        if !focused {
                            review.peek(false)
                        }
                    }
                if !review.isBeforeAfter || review.activeSource(frame) != nil {
                    VStack(alignment: .leading, spacing: 6) {
                        if review.frames.count > 1, !review.isBeforeAfter {
                            Alternatives(review: review)
                        }
                        FrameChoices(review: review, frame: frame,
                                     showChoices: !review.isBeforeAfter)
                    }.frame(maxWidth: max(previewWidth(frame), 360)).frame(maxWidth: .infinity)
                }
                NoteEditor(review: review, displayed: [frame])
            } else {
                let frames = review.frames
                if review.isBeforeAfter, let summary = review.pair?.exceptionSummary {
                    Text(summary)
                }
                if let first = frames.first {
                    HStack(alignment: .top, spacing: ComparisonLayout.spacing) {
                        ForEach(frames.indices, id: \.self) { index in
                            card(frames[index], index: index, first: first)
                        }
                    }
                    NoteEditor(review: review, displayed: frames)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .inspection(review, ready: heavyAttachmentsReady)
        .task(id: heavyAttachmentsReady ? rasters : nil) {
            guard heavyAttachmentsReady, !review.inspecting else { return }
            await review.prepare(visibleFrames)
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

    private func card(_ frame: VisualFrame, index: Int, first: VisualFrame) -> some View {
        let chosen = review.chosen(frame)
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let comparing = review.peeking || review.baseline
        return VStack(alignment: .leading, spacing: 0) {
            ComparisonCanvas(review: review, frame: comparing ? first : frame,
                             framed: false)
                .allowsHitTesting(!comparing)
            FrameChoices(review: review, frame: frame)
                .padding(.horizontal, 8).disabled(comparing)
        }
        .padding(.bottom, 8)
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .background(hovered == index ? palette.hover : palette.well, in: shape)
        .overlay {
            shape.strokeBorder(chosen ? Color.meatbox : palette.separator,
                               lineWidth: chosen ? 2 : 1 / scale).allowsHitTesting(false)
        }
        .onHover { inside in
            if inside {
                hovered = index
            } else if hovered == index {
                hovered = nil
            }
        }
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
