import MeatboxCore
import SwiftUI

struct DraftOwner: Hashable {
    let accountId: AccountId
    let requestId: RequestId
    let attachments: ObjectIdentifier
}

struct ComparisonCanvas: View {
    let review: VisualReview
    let frame: VisualFrame
    @State private var dragStart: NormalizedPoint?
    @Environment(\.displayScale) private var displayScale
    @Namespace private var canvas

    var body: some View {
        VStack(alignment: .leading) {
            GeometryReader { geometry in
                let image = review.image(for: frame)
                if let image, let mapper = mapper(image, size: geometry.size) {
                    ZStack(alignment: .topLeading) {
                        imageLayer(image, mapper: mapper)
                        if let source = review.activeSource(frame) {
                            ForEach(review.annotations.pins(for: source), id: \.number) { pin in
                                pinMarker(pin, mapper: mapper)
                            }
                        }
                    }
                    .frame(width: geometry.size.width, height: geometry.size.height,
                           alignment: .topLeading)
                    .coordinateSpace(name: canvas)
                    .clipped()
                    .contentShape(Rectangle())
                } else if loading {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView(
                        frame.attachment?.mediaType.hasPrefix("image/") == false
                            ? "Not an image" : "Image unavailable",
                        systemImage: "photo"
                    )
                }
            }
            .frame(height: 320)
            .background(.quaternary)
            Text(frame.label).font(.headline)
        }
    }

    private var loading: Bool {
        frame.media != nil && !review.failed(frame)
    }

    private func mapper(_ image: VerifiedImage, size: CGSize) -> SourceCoordinateMapper? {
        let viewport = PixelSize(width: size.width, height: size.height)
        func mapper(panOffset: ViewportPoint) -> SourceCoordinateMapper? {
            SourceCoordinateMapper(
                sourcePixelSize: image.sourceSize, exifOrientation: image.orientation,
                viewportSize: viewport,
                fitMode: review.actualPixels ? .actualPixels(displayScale: displayScale) : .fit,
                zoomScale: review.zoom, panOffset: panOffset
            )
        }
        return mapper(panOffset: .zero).flatMap { centered in
            mapper(panOffset: SourceCoordinateMapper.clampedPanOffset(
                focus: review.focus, imageSize: centered.imageSize, viewportSize: viewport
            ))
        }
    }

    private func imageLayer(
        _ image: VerifiedImage, mapper: SourceCoordinateMapper
    ) -> some View {
        ZStack(alignment: .topLeading) {
            Image(image.pixels, scale: 1, orientation: .up,
                  label: Text(frame.attachment?.accessibleDescription ?? frame.label))
                .resizable()
                .frame(width: mapper.imageSize.width, height: mapper.imageSize.height)
                .offset(x: mapper.imageOrigin.horizontal, y: mapper.imageOrigin.vertical)
                .allowsHitTesting(false)
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { location in
                    guard review.editable, review.annotating,
                          let source = review.activeSource(frame),
                          let point = mapper.viewportToSource(.init(x: location.x, y: location.y))
                    else { return }
                    review.annotations.placePin(on: source, at: point)
                }
                .gesture(
                    panGesture(mapper),
                    including: review.zoom > 1 || review.actualPixels ? .all : .subviews
                )
        }
    }

    private func panGesture(_ mapper: SourceCoordinateMapper) -> some Gesture {
        DragGesture(coordinateSpace: .named(canvas))
            .onChanged { drag in
                let start = dragStart ?? mapper.viewportCenter
                dragStart = start
                review.focus = mapper.panning(
                    review.focus, from: start,
                    by: ViewportPoint(x: drag.translation.width, y: drag.translation.height)
                )
            }
            .onEnded { _ in dragStart = nil }
    }

    @ViewBuilder private func pinMarker(
        _ pin: AnchoredPin, mapper: SourceCoordinateMapper
    ) -> some View {
        let position = mapper.sourceToViewport(pin.point)
        if mapper.viewportToSource(position) != nil {
            Text("\(pin.number)")
                .font(.headline.monospacedDigit())
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(.indigo, in: Circle())
                .overlay(Circle().stroke(.white, lineWidth: 2))
                .contentShape(Rectangle())
                .gesture(DragGesture(coordinateSpace: .named(canvas)).onChanged { drag in
                    let tap = ViewportPoint(x: drag.location.x, y: drag.location.y)
                    if let point = mapper.viewportToSource(tap) {
                        review.annotations.movePin(pin.number, to: point)
                    }
                })
                .accessibilityLabel("Pin \(pin.number)")
                .accessibilityActions { pinActions(pin, mapper) }
                .contextMenu { pinActions(pin, mapper) }
                .disabled(!review.editable)
                .position(x: position.horizontal, y: position.vertical)
        }
    }

    @ViewBuilder private func pinActions(
        _ pin: AnchoredPin, _ mapper: SourceCoordinateMapper
    ) -> some View {
        Button("Move left") { nudge(pin, mapper, -1, 0) }
        Button("Move right") { nudge(pin, mapper, 1, 0) }
        Button("Move up") { nudge(pin, mapper, 0, -1) }
        Button("Move down") { nudge(pin, mapper, 0, 1) }
        Button("Remove") { review.annotations.removePin(pin.number) }
    }

    private func nudge(
        _ pin: AnchoredPin, _ mapper: SourceCoordinateMapper, _ deltaX: Double, _ deltaY: Double
    ) {
        let position = mapper.sourceToViewport(pin.point)
        let tap = ViewportPoint(x: position.horizontal + deltaX, y: position.vertical + deltaY)
        if let point = mapper.viewportToSource(tap) {
            review.annotations.movePin(pin.number, to: point)
        }
    }
}

struct FrameChoices: View {
    let review: VisualReview
    let frame: VisualFrame

    var body: some View {
        if frame.sources.count > 1 {
            Picker("Candidate", selection: Binding(
                get: { review.activeSource(frame)?.candidateId ?? "" },
                set: { review.annotations.inspect($0) }
            )) {
                ForEach(frame.sources, id: \.self) { source in
                    Text(review.choice(for: source)?.label ?? source.candidateId)
                        .tag(source.candidateId)
                }
            }
            .pickerStyle(.segmented)
        }
        ForEach(frame.sources, id: \.self) { source in
            if let choice = review.choice(for: source) {
                ChoiceButton(review: review, choice: choice)
            }
        }
        if let source = review.activeSource(frame) {
            FrameNotes(review: review, source: source)
        }
    }
}

struct FrameNotes: View {
    let review: VisualReview
    let source: VisualSource

    var body: some View {
        Group {
            noteButton("Candidate note", target: .candidate(source))
            ForEach(review.annotations.pins(for: source), id: \.number) { pin in
                HStack {
                    noteButton("Pin \(pin.number) note", target: .pin(pin.number))
                    Button("Remove", role: .destructive) {
                        review.annotations.removePin(pin.number)
                    }
                    .accessibilityLabel("Remove pin \(pin.number)")
                }
            }
        }
        .disabled(!review.editable)
    }

    private func noteButton(_ title: String, target: VisualAnnotationStore.Editor) -> some View {
        let text = review.annotations.text(for: target)
        return Button {
            review.annotations.beginNoteEdit(for: target)
        } label: {
            Label(text.isEmpty ? title : "\(title) · \(text)", systemImage: "pencil")
        }
    }
}
