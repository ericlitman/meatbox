import MeatboxCore
import SwiftUI

struct ReceiptEvidence: View {
    let review: VisualReview

    var body: some View {
        let frames = review.frames
        let selected = frames.firstIndex(where: review.chosen)
        let index = selected ?? 0
        let lead = frames[index]
        VStack(alignment: .leading, spacing: 8) {
            ComparisonCanvas(review: review, frame: lead, fixedHeight: Appearance.evidenceHeight)
                .overlay(alignment: .bottomTrailing) {
                    Button("Inspect", systemImage: "arrow.up.left.and.arrow.down.right") {
                        inspect(index)
                    }
                    .labelStyle(.iconOnly).buttonStyle(ReaderButton()).help("Inspect image")
                    .background(.regularMaterial, in: Circle()).padding(8)
                }
            if selected != nil {
                Label("Your choice · \(lead.label)", systemImage: "checkmark.circle.fill")
                    .font(.footnote.weight(.medium)).foregroundStyle(Color.meatbox)
            } else {
                Text(lead.label).font(.footnote)
            }
            if let source = review.activeSource(lead) {
                let count = review.annotations.pins(for: source).count
                if count > 0 {
                    Label(count == 1 ? "1 pin" : "\(count) pins", systemImage: "mappin")
                        .font(.footnote).foregroundStyle(Appearance.detail)
                }
            }
            if frames.count > 1 {
                Text("Other options").sectionLabelStyle().padding(.top, 12)
                ScrollView(.horizontal) {
                    HStack(spacing: 12) {
                        ForEach(frames.indices, id: \.self) { other in
                            if other != index {
                                let frame = frames[other]
                                Button { inspect(other) } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        if let media = frame.media {
                                            RowThumbnail(media: media, files: review.attachments,
                                                         side: 72, height: 96).id(media.digest)
                                        } else {
                                            Image(systemName: "photo").frame(width: 72, height: 96)
                                        }
                                        Text(frame.label).font(.footnote)
                                            .foregroundStyle(Appearance.detail)
                                    }
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(review.chosen(frame) || selected == nil ?
                                    frame.label : "\(frame.label), not chosen")
                            }
                        }
                    }
                }.scrollIndicators(.hidden)
            }
        }
        .frame(maxWidth: Appearance.measure)
        .task(id: review.inspecting ? nil : lead) {
            if !review.inspecting {
                await review.prepare([lead])
            }
        }
        .inspection(review)
    }

    private func inspect(_ index: Int) {
        review.inspect(index)
        review.inspecting = true
    }
}

extension View {
    func inspection(_ review: VisualReview) -> some View {
        @Bindable var state = review
        #if os(iOS)
            return fullScreenCover(isPresented: $state.inspecting) {
                ComparisonInspection(review: review)
            }
        #else
            return sheet(isPresented: $state.inspecting) {
                ComparisonInspection(review: review).frame(minWidth: 480, minHeight: 540)
            }
        #endif
    }
}

private struct ComparisonInspection: View {
    let review: VisualReview
    @State private var chrome = true

    var body: some View {
        GeometryReader { geometry in
            if !review.frames.isEmpty {
                let frame = review.frames[review.displayedIndex]
                ComparisonCanvas(review: review, frame: frame, framed: false,
                                 fixedHeight: geometry.size.height)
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
                        if !review.annotating {
                            chrome.toggle()
                        }
                    })
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if chrome {
                ViewThatFits {
                    HStack(spacing: 8) { ZoomControls(review: review); tools }
                    VStack { HStack { tools }; ZoomControls(review: review) }
                }.padding(.horizontal, Appearance.inset).padding(.vertical, 8)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if chrome, review.frames.count > 1 {
                ScrollView {
                    Alternatives(review: review)
                }.scrollBounceBehavior(.basedOnSize)
                    .frame(maxHeight: 160).fixedSize(horizontal: false, vertical: true)
                    .padding(Appearance.inset)
            }
        }
        .task(id: review.flipFrames) { await review.prepare(review.flipFrames) }
        .tint(.meatbox)
        #if os(iOS)
            .toolbarVisibility(chrome ? .visible : .hidden, for: .navigationBar)
            .statusBarHidden(!chrome)
            .persistentSystemOverlays(chrome ? .automatic : .hidden)
        #endif
    }

    @ViewBuilder private var tools: some View {
        Spacer()
        CanvasTools(review: review)
        Button("Done") { review.inspecting = false }.buttonStyle(CanvasTool(active: false))
            .keyboardShortcut(.cancelAction)
    }
}

struct CanvasGestures: ViewModifier {
    let review: VisualReview
    @State private var start: Double?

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
            .simultaneousGesture(DragGesture(minimumDistance: 32).onEnded { drag in
                guard review.zoom == 1, !review.actualPixels, !review.annotating,
                      abs(drag.translation.width) > abs(drag.translation.height) else { return }
                review.inspect(review.displayedIndex + (drag.translation.width < 0 ? 1 : -1))
            })
    }
}
