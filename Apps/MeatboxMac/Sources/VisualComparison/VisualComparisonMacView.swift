import MeatboxCore
import SwiftUI

struct PlatformComparison: View {
    private static let spacing: CGFloat = 12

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
        VStack(alignment: .leading, spacing: Self.spacing) {
            if review.isBeforeAfter, let summary = review.pair?.exceptionSummary {
                Text(summary)
            }
            if review.isPairFlipMode {
                HStack {
                    if flipping || review.versions.all.count > 1 {
                        BeforeAfterSwitch(review: review)
                    }
                    ZoomControls(zoom: review.zoom, layoutToggle: layoutToggle)
                    CanvasTools(review: review)
                }
            } else {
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
                let pairSize = ComparisonLayout.pairImageSize(
                    containerWidth: width, aspectRatio: review.pairAspectRatio,
                    availableHeight: availablePairHeight.map(Double.init), phone: false
                )
                ComparisonCanvas(review: review, frame: frame,
                                 fixedSize: review.isPairFlipMode
                                     ? CGSize(width: pairSize.width, height: pairSize.height) : nil,
                                 inset: review.isPairFlipMode ? 0 : 8,
                                 showFrameLabel: !review.isPairFlipMode,
                                 allowDoubleTap: !review.isPairFlipMode,
                                 onFlip: review.isPairFlipMode ? { review.flipPairSide() } : nil,
                                 onOpen: review.isPairFlipMode
                                     ? nil : { review.open(review.displayedIndex) })
                    .frame(maxWidth: review.isPairFlipMode ? pairSize.width : previewWidth(frame))
                    .frame(maxWidth: .infinity)
                    .background {
                        if review.isPairFlipMode {
                            GeometryReader { proxy in
                                Color.clear.preference(key: PairBudgetMeasurements.self,
                                                       value: .init(imageHeight: proxy.size.height))
                            }
                        }
                    }
                    .focusable()
                    .focused($focused)
                    .cardFocus(.image)
                    .onKeyPress(.space, phases: [.down, .up, .repeat]) { press in
                        if review.isPairFlipMode {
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
                if !review.isPairFlipMode || review.activeSource(frame) != nil {
                    VStack(alignment: .leading, spacing: 6) {
                        if review.frames.count > 1, !review.isPairFlipMode {
                            Alternatives(review: review)
                        }
                        FrameChoices(review: review, frame: frame,
                                     showChoices: !review.isBeforeAfter)
                    }.frame(maxWidth: max(previewWidth(frame), 360)).frame(maxWidth: .infinity)
                }
                annotationNotes([frame])
            } else {
                let frames = review.frames
                if let first = frames.first {
                    HStack(alignment: .top, spacing: ComparisonLayout.spacing) {
                        ForEach(frames.indices, id: \.self) { index in
                            card(frames[index], index: index, first: first)
                        }
                    }
                    annotationNotes(frames)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width.rounded(.down) } action: { width = $0 }
        .inspection(review, ready: heavyAttachmentsReady)
        .task(id: heavyAttachmentsReady ? rasters : nil) {
            guard heavyAttachmentsReady, !review.inspecting else { return }
            await review.prepare(visibleFrames)
        }
        .onChange(of: flipping, initial: true) {
            review.sideBySide = !flipping
            if review.earlierOnScreen != nil {
                review.tool = nil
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

    @ViewBuilder private func annotationNotes(_ displayed: [VisualFrame]) -> some View {
        let notes = review.edits(displayed) || !review.annotations.marks.isEmpty
            || review.versions.shown?.exchanges.isEmpty == false
        if notes, !review.inspecting {
            VStack(alignment: .leading, spacing: Self.spacing) {
                VersionNotes(review: review)
                NoteEditor(review: review, displayed: displayed)
                MarkList(review: review)
                SendMarks(review: review)
            }
            .background {
                GeometryReader { proxy in
                    Color.clear.preference(key: PairBudgetMeasurements.self,
                                           value: .init(notesHeight: proxy.size.height
                                               + Self.spacing))
                }
            }
        }
    }

    private func card(_ frame: VisualFrame, index: Int, first: VisualFrame) -> some View {
        let chosen = review.chosen(frame)
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let comparing = review.peeking || review.baseline
        return VStack(alignment: .leading, spacing: 0) {
            ComparisonCanvas(review: review, frame: comparing ? first : frame,
                             framed: false, onOpen: { review.open(index) })
                .allowsHitTesting(!comparing)
            FrameChoices(review: review, frame: frame, showChoices: !review.isBeforeAfter)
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

    private var layoutToggle: (label: String, action: () -> Void)? {
        guard !automatic, review.frames.count > 1 else { return nil }
        return (review.flipInPlace ? "Side by side" : "Single image", {
            review.flipInPlace.toggle()
        })
    }

    private var tools: some View {
        HStack(spacing: 16) {
            ZoomControls(zoom: review.zoom, layoutToggle: layoutToggle)
            HStack(spacing: 8) { CanvasTools(review: review) }
        }
    }
}
