import MeatboxCore
import SwiftUI

extension View {
    func inspection(_ review: VisualReview, ready: Bool = true) -> some View {
        @Bindable var state = review
        let presented = ready ? $state.inspecting : .constant(false)
        #if os(iOS)
            return fullScreenCover(isPresented: presented) {
                ComparisonInspection(review: review)
                    .onAppear { review.inspectFillHeight = review.isBeforeAfter }
            }
        #else
            #if os(macOS)
                let visible = NSScreen.main?.visibleFrame.size
                let source = review.maxInspectorSourceSize
                let chrome = PixelSize(width: 0,
                                       height: review.isPairFlipMode && review.pairOptions.count > 1
                                           ? 112 : 100)
                let size = ComparisonLayout.macInspectorSize(
                    source: source,
                    visible: visible.map { PixelSize(width: $0.width, height: $0.height) },
                    chrome: chrome
                )
            #endif
            return sheet(isPresented: presented) {
                ComparisonInspection(review: review)
                #if os(macOS)
                    .frame(width: size.width, height: size.height)
                    .presentationSizing(.fitted)
                #else
                    .frame(minWidth: 480, minHeight: 540)
                #endif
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
                                 defaultFitMode: review.inspectFillHeight ? .fill : .fit,
                                 showFrameLabel: !review.isPairFlipMode,
                                 onFlip: review.isPairFlipMode ? { review.flipPairSide() } : nil)
                #if os(iOS)
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { viewport in
                        guard review.inspectFillHeight, review.zoom == 1,
                              let image = review.image(for: frame) else { return }
                        let floor = ComparisonLayout.readableInspectZoom(
                            source: image.orientedSize,
                            viewport: PixelSize(width: viewport.width, height: viewport.height)
                        )
                        if floor > review.zoom {
                            review.zoom = floor
                        }
                    }
                #endif
                    .overlay(alignment: .topLeading) {
                        if chrome, review.chosen(frame) {
                            Label("Your choice", systemImage: "checkmark.circle.fill")
                                .font(.footnote.weight(.semibold)).foregroundStyle(Color.meatbox)
                                .padding(8).background(.regularMaterial, in: Capsule()).padding()
                                .allowsHitTesting(false)
                        }
                    }
                    .modifier(CanvasGestures(review: review))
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
            if chrome, review.isPairFlipMode {
                pairNavigation
            } else if chrome, let frame = review.displayedFrame {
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
            ViewThatFits {
                HStack(spacing: 8) {
                    Text(position
                        .total > 1 ?
                        "\(pair.name) · \(position.index) of \(position.total)" : pair.name)
                    ZoomControls(review: review)
                    CanvasTools(review: review)
                    done
                }
                VStack {
                    Text(position
                        .total > 1 ?
                        "\(pair.name) · \(position.index) of \(position.total)" : pair.name)
                    HStack {
                        ZoomControls(review: review)
                        CanvasTools(review: review)
                        done
                    }
                }
            }.padding(.horizontal, Appearance.inset).padding(.vertical, 8)
        } else {
            ViewThatFits {
                HStack(spacing: 8) { ZoomControls(review: review); tools }
                VStack { HStack { tools }; ZoomControls(review: review) }
            }.padding(.horizontal, Appearance.inset).padding(.vertical, 8)
        }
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
            review.reset()
            review.inspectFillHeight = false
        }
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

struct CanvasGestures: ViewModifier {
    let review: VisualReview
    @State private var start: Double?
    @State private var claimed = false

    func body(content: Content) -> some View {
        content
            .simultaneousGesture(MagnifyGesture().onChanged { value in
                if start == nil {
                    start = review.zoom
                }
                review.zoom = max(1, (start ?? 1) * value.magnification)
            }.onEnded { _ in start = nil })
            .simultaneousGesture(TapGesture(count: 2).onEnded {
                guard !review.annotating else { return }
                if review.zoom > 1 || review.actualPixels {
                    review.reset()
                } else {
                    review.zoom = 2
                }
            })
            .simultaneousGesture(DragGesture(minimumDistance: 32).onChanged { _ in
                if review.dragging {
                    claimed = true
                }
            }.onEnded { drag in
                defer { claimed = false }
                guard !review.isBeforeAfter, !review.inspectFillHeight,
                      !claimed, !review.dragging, review.zoom == 1, !review.actualPixels,
                      !review.annotating,
                      abs(drag.translation.width) > abs(drag.translation.height) else { return }
                review.inspect(review.displayedIndex + (drag.translation.width < 0 ? 1 : -1))
            })
    }
}
