import MeatboxCore
import SwiftUI

typealias VisualComparisonMacView = ComparisonReview

struct PlatformComparison: View {
    private static let columnSpacing: CGFloat = 12
    private static let minimumColumnWidth: CGFloat = 280

    let review: VisualReview
    @State private var flipping = false
    @State private var width = 0.0
    @FocusState private var focused: Bool

    private var narrow: Bool {
        let count = CGFloat(review.frames.count)
        return count > 1 && width > 0
            && (width - Self.columnSpacing * (count - 1)) / count < Self.minimumColumnWidth
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            content
        }
        .task(id: visibleFrames) { await review.prepare(visibleFrames) }
    }

    private var visibleFrames: [VisualFrame] {
        flipping ? review.flipFrames : review.frames
    }

    @ViewBuilder private var content: some View {
        if review.frames.count > 1 {
            HStack {
                Toggle("Flip in place", isOn: $flipping)
                    .toggleStyle(.button)
                    .onChange(of: flipping) {
                        review.annotations.endNoteEdit()
                        if flipping, review.viewedIndex == 0 {
                            review.inspect(1)
                        }
                        review.peek(false)
                    }
                Toggle("1:1", isOn: Binding(
                    get: { review.actualPixels && review.zoom == 1 },
                    set: { actual in
                        review.actualPixels = actual
                        review.zoom = 1
                        review.focus = .center
                    }
                ))
                .toggleStyle(.button)
                if flipping {
                    BaselineButton(review: review)
                    Text("Hold Space for baseline").foregroundStyle(.secondary)
                }
            }
        }
        if flipping {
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
                    review.peek(press.phase != .up)
                    return .handled
                }
                .onChange(of: focused) {
                    if !focused {
                        review.peek(false)
                    }
                }
        } else {
            if narrow {
                Label("Collapse the sidebar for wider images", systemImage: "sidebar.left")
            }
            HStack(alignment: .top, spacing: Self.columnSpacing) {
                ForEach(review.frames.indices, id: \.self) { index in
                    column(review.frames[index])
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        }
        NoteEditor(review: review, displayed: displayedFrames)
    }

    private var displayedFrames: [VisualFrame] {
        flipping ? [review.frames[review.displayedIndex]] : review.frames
    }

    private func column(_ frame: VisualFrame) -> some View {
        VStack(alignment: .leading) {
            ComparisonCanvas(review: review, frame: frame)
                .simultaneousGesture(TapGesture().onEnded {
                    if flipping, review.annotations.editor == nil {
                        focused = true
                    }
                })
            FrameChoices(review: review, frame: frame)
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
    }
}
