import MeatboxCore
import SwiftUI

extension View {
    func inspection(_ review: VisualReview, ready: Bool = true) -> some View {
        @Bindable var state = review
        let presented = ready ? $state.inspecting : .constant(false)
        #if os(iOS)
            return fullScreenCover(isPresented: presented) {
                ComparisonInspection(review: review)
                    .onAppear { review.zoom.fill = review.isBeforeAfter }
            }
        #else
            let visible = NSScreen.main?.visibleFrame.size
            let source = review.maxInspectorSourceSize
            let chrome = PixelSize(width: 0,
                                   height: review.isPairFlipMode ? 120 : 100)
            let size = ComparisonLayout.macInspectorSize(
                source: source,
                visible: visible.map { PixelSize(width: $0.width, height: $0.height) },
                chrome: chrome
            )
            return sheet(isPresented: presented) {
                ComparisonInspection(review: review)
                    .frame(width: size.width, height: size.height)
                    .presentationSizing(.fitted)
            }
        #endif
    }
}

private struct ComparisonInspection: View {
    let review: VisualReview
    @State private var chrome = true

    var body: some View {
        GeometryReader { geometry in
            if let frame = review.displayedFrame {
                ComparisonCanvas(review: review, frame: frame, framed: false,
                                 fixedHeight: review.isPairFlipMode ? nil : geometry.size.height,
                                 fixedSize: review.isPairFlipMode
                                     ? CGSize(
                                         width: geometry.size.width,
                                         height: geometry.size.height
                                     )
                                     : nil,
                                 inset: review.isPairFlipMode ? 0 : 8,
                                 defaultFitMode: review.zoom.fill
                                     ? .fill(minimumScale: ComparisonLayout.readableInspectScale)
                                     : .fit,
                                 showFrameLabel: !review.isPairFlipMode,
                                 onFlip: review.isPairFlipMode ? { review.flipPairSide() } : nil)
                    .overlay(alignment: .topLeading) {
                        if chrome, review.chosen(frame) {
                            Label("Your choice", systemImage: "checkmark.circle.fill")
                                .font(.footnote.weight(.semibold)).foregroundStyle(Color.meatbox)
                                .padding(8).background(.regularMaterial, in: Capsule()).padding()
                                .allowsHitTesting(false)
                        }
                    }
                    .modifier(AlternativeSwipeGesture(review: review))
                    .simultaneousGesture(TapGesture().onEnded {
                        if !review.annotating, !review.isPairFlipMode {
                            chrome.toggle()
                        }
                    })
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if chrome {
                topBar
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if chrome {
                VStack(spacing: 0) {
                    if review.isBeforeAfter, !review.annotations.marks.isEmpty {
                        markNotes
                    }
                    if review.isPairFlipMode {
                        pairNavigation
                    } else if let frame = review.displayedFrame {
                        alternatives(frame)
                    }
                }
            }
        }
        .task(id: review.rasters(review.flipFrames)) { await review.prepare(review.flipFrames) }
        .onDisappear { finishInspection() }
        .tint(.meatbox)
        #if os(iOS)
            .toolbarVisibility(chrome ? .visible : .hidden, for: .navigationBar)
            .statusBarHidden(!chrome)
            .persistentSystemOverlays(chrome ? .automatic : .hidden)
        #endif
    }

    @ViewBuilder private var topBar: some View {
        if review.isBeforeAfter, let pair = review.pair, let position = review.pairPosition {
            let title = position.total > 1
                ? "\(pair.name) · \(position.index) of \(position.total)" : pair.name
            ViewThatFits {
                HStack(spacing: 8) {
                    Text(title)
                    pairZoom
                    CanvasTools(review: review)
                    done
                }
                VStack {
                    HStack {
                        Text(title)
                        Spacer()
                        done
                    }
                    WrappingRow {
                        pairZoom
                        CanvasTools(review: review)
                    }
                }
            }.padding(.horizontal, Appearance.inset).padding(.vertical, 8)
        } else {
            ViewThatFits {
                HStack(spacing: 8) { ZoomControls(zoom: review.zoom); tools }
                VStack { HStack { tools }; ZoomControls(zoom: review.zoom) }
            }.padding(.horizontal, Appearance.inset).padding(.vertical, 8)
        }
    }

    private var pairZoom: some View {
        #if os(iOS)
            ZoomControls(zoom: review.zoom, showFill: true)
        #else
            ZoomControls(zoom: review.zoom)
        #endif
    }

    @ViewBuilder private var tools: some View {
        Spacer()
        CanvasTools(review: review)
        Button("Done") { finishInspection() }.buttonStyle(CanvasTool(active: false))
            .keyboardShortcut(.cancelAction)
    }

    private var done: some View {
        Button("Done") { finishInspection() }.buttonStyle(CanvasTool(active: false))
            .keyboardShortcut(.cancelAction)
    }

    private func finishInspection() {
        review.inspecting = false
        if review.isBeforeAfter {
            review.zoom.reset()
            review.zoom.fill = false
        }
    }

    @ViewBuilder private func alternatives(_ frame: VisualFrame) -> some View {
        if review.frames.count > 1 || frame.sources.count > 1 {
            VStack(spacing: 8) {
                CandidatePicker(review: review, frame: frame)
                if review.frames.count > 1 {
                    ScrollView {
                        Alternatives(review: review)
                    }.scrollBounceBehavior(.basedOnSize)
                        .frame(maxHeight: 160).fixedSize(horizontal: false, vertical: true)
                }
            }.padding(Appearance.inset)
        }
    }

    private var markNotes: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    NoteEditor(review: review, displayed: review.displayedFrame.map { [$0] } ?? [])
                    MarkList(review: review)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: 160).fixedSize(horizontal: false, vertical: true)
            SendMarks(review: review)
        }
        .padding(.horizontal, Appearance.inset).padding(.top, 8)
    }

    private var pairNavigation: some View {
        VStack(spacing: 8) {
            #if os(macOS)
                HStack {
                    if review.pairOptions.count > 1 {
                        PairTabs(review: review)
                    }
                    Button("Previous") { review.stepPair(-1) }
                        .disabled(!review.canStepPair(-1) || review.annotations.editor != nil)
                        .keyboardShortcut(.leftArrow, modifiers: [])
                    BeforeAfterSwitch(review: review)
                    Button("Next") { review.stepPair(1) }
                        .disabled(!review.canStepPair(1) || review.annotations.editor != nil)
                        .keyboardShortcut(.rightArrow, modifiers: [])
                }
            #else
                HStack(spacing: 4) {
                    Button { review.stepPair(-1) } label: {
                        Text("Previous").frame(minHeight: Appearance.target)
                            .contentShape(Rectangle())
                    }
                    .disabled(!review.canStepPair(-1) || review.annotations.editor != nil)
                    BeforeAfterSwitch(review: review)
                    Button { review.stepPair(1) } label: {
                        Text("Next").frame(minHeight: Appearance.target)
                            .contentShape(Rectangle())
                    }
                    .disabled(!review.canStepPair(1) || review.annotations.editor != nil)
                }
            #endif
        }.padding(Appearance.inset)
    }
}

struct WrappingRow: Layout {
    private struct Row {
        let indices: [Int]
        let width: CGFloat
        let height: CGFloat
    }

    var alignment: HorizontalAlignment = .center
    var spacing: CGFloat = 8

    func sizeThatFits(
        proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()
    ) -> CGSize {
        let rows = rows(for: subviews, maxWidth: proposal.width ?? .infinity)
        let widest = rows.map(\.width).max() ?? 0
        let width = if let proposed = proposal.width, proposed.isFinite {
            max(proposed, widest)
        } else {
            widest
        }
        let height = rows.map(\.height).reduce(0, +)
            + CGFloat(max(rows.count - 1, 0)) * spacing
        return CGSize(width: width, height: height)
    }

    func placeSubviews(
        in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()
    ) {
        var rowY = bounds.minY
        for row in rows(for: subviews, maxWidth: bounds.width) {
            var itemX: CGFloat = if alignment == .trailing {
                bounds.maxX - row.width
            } else if alignment == .center {
                bounds.minX + (bounds.width - row.width) / 2
            } else {
                bounds.minX
            }
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(
                    at: CGPoint(x: itemX, y: rowY + (row.height - size.height) / 2),
                    proposal: ProposedViewSize(size)
                )
                itemX += size.width + spacing
            }
            rowY += row.height + spacing
        }
    }

    private func rows(for subviews: Subviews, maxWidth: CGFloat) -> [Row] {
        var result: [Row] = []
        var indices: [Int] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            let next = indices.isEmpty ? size.width : width + spacing + size.width
            if !indices.isEmpty, next > maxWidth {
                result.append(Row(indices: indices, width: width, height: height))
                indices = [index]
                width = size.width
                height = size.height
            } else {
                indices.append(index)
                width = next
                height = max(height, size.height)
            }
        }
        if !indices.isEmpty {
            result.append(Row(indices: indices, width: width, height: height))
        }
        return result
    }
}
