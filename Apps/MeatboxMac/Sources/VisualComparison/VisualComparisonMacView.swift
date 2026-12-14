import MeatboxCore
import SwiftUI

typealias VisualComparisonMacView = ComparisonReview

struct PlatformComparison: View {
    let review: VisualReview
    @State private var flipping = false
    @State private var width = 0.0
    @FocusState private var focused: Bool

    private var single: Bool {
        flipping || review.frames.count > 3
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            content
        }
        .task(id: visibleFrames) { await review.prepare(visibleFrames) }
    }

    private var visibleFrames: [VisualFrame] {
        single ? review.flipFrames : review.frames
    }

    @ViewBuilder private var content: some View {
        if review.frames.count > 1 {
            HStack {
                if review.frames.count <= 3 {
                    Toggle("Flip in place", isOn: $flipping)
                        .toggleStyle(.button)
                        .onChange(of: flipping) {
                            if flipping, review.viewedIndex == 0 {
                                review.inspect(1)
                            }
                            review.peeking = false
                        }
                }
                Toggle("1:1", isOn: Binding(
                    get: { review.actualPixels && review.zoom == 1 },
                    set: { actual in
                        review.actualPixels = actual
                        review.zoom = 1
                        review.pan = .zero
                    }
                ))
                .toggleStyle(.button)
                if single {
                    BaselineButton(review: review)
                    Text("Hold Space for baseline").foregroundStyle(.secondary)
                }
            }
        }
        if single {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 120))]) {
                ForEach(review.frames.indices, id: \.self) { index in
                    Button(review.frames[index].label) { review.inspect(index) }
                        .buttonStyle(.bordered)
                }
            }
            column(review.frames[review.displayedIndex])
                .focusable()
                .focused($focused)
                .onKeyPress(.space, phases: [.down, .up, .repeat]) { press in
                    review.peeking = press.phase != .up
                    return .handled
                }
                .onChange(of: focused) {
                    if !focused {
                        review.peeking = false
                    }
                }
        } else {
            if review.frames.count == 3, width > 0, (width - 24) / 3 < 280 {
                Label("Collapse the sidebar for wider images", systemImage: "sidebar.left")
            }
            HStack(alignment: .top, spacing: 12) {
                ForEach(review.frames.indices, id: \.self) { index in
                    column(review.frames[index])
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        }
    }

    private func column(_ frame: VisualFrame) -> some View {
        VStack(alignment: .leading) {
            ComparisonCanvas(review: review, frame: frame)
                .simultaneousGesture(TapGesture().onEnded {
                    if single, review.annotations.editor == nil {
                        focused = true
                    }
                })
            if let source = frame.source, let choice = review.choice(for: source) {
                ChoiceButton(review: review, choice: choice)
                FrameNotes(review: review, source: source)
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
    }
}
