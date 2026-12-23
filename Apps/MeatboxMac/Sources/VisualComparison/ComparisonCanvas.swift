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
    var framed = true
    var fixedHeight: CGFloat?
    var fixedSize: CGSize?
    var inset: CGFloat = 8
    var defaultFitMode: SourceCoordinateMapper.FitMode = .fit
    var showFrameLabel = true
    var onFlip: (() -> Void)?
    @GestureState private var dragStart: NormalizedPoint?
    @GestureState private var movingPin = false
    @Environment(\.displayScale) private var displayScale
    @Namespace private var canvas
    @Environment(\.readerHeight) private var available
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.palette) private var palette

    private var height: CGFloat {
        #if os(iOS)
            ComparisonLayout.wellHeight(available: available - Appearance.target, phone: true)
        #else
            Appearance.comparisonHeight(available)
        #endif
    }

    var body: some View {
        VStack(alignment: .leading) {
            GeometryReader { geometry in
                let image = review.image(for: frame)
                if let image, let mapper = mapper(image, size: geometry.size) {
                    ZStack(alignment: .topLeading) {
                        imageLayer(image, mapper: mapper, viewport: geometry.size)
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
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if !review.annotating {
                                onFlip?()
                            }
                        }
                } else {
                    ContentUnavailableView(
                        frame.attachment?.mediaType.hasPrefix("image/") == false
                            ? "Not an image" : "Image unavailable",
                        systemImage: "photo"
                    )
                    .contentShape(Rectangle())
                    .onTapGesture {
                        guard !review.annotating, let onFlip else { return }
                        onFlip()
                    }
                }
            }
            .onChange(of: dragStart != nil || movingPin) { _, active in
                review.dragging = active
            }
            .padding(inset)
            .frame(width: fixedSize?.width, height: fixedSize?.height ?? fixedHeight ?? height)
            .background(palette.well)
            .clipShape(.rect(cornerRadius: review.inspecting ? 0 : 12, style: .continuous))
            .overlay {
                let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
                if framed {
                    shape.strokeBorder(review.chosen(frame) ? Color.meatbox :
                        contrast == .increased ? palette.metadata : palette.separator,
                        lineWidth: review.chosen(frame) ? 2 : 1 / displayScale)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if review.lacksSourcePixels(frame) {
                    Label("Full resolution unavailable", systemImage: "exclamationmark.triangle")
                        .font(Appearance.metadata)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(.regularMaterial, in: Capsule())
                        .padding(12)
                        .allowsHitTesting(false)
                }
            }
            if showFrameLabel, frame.sources.isEmpty, review.editable {
                Text(frame.label).font(Appearance.section)
            }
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
                fitMode: review.showsSourcePixels(frame)
                    ? .actualPixels(displayScale: displayScale) : defaultFitMode,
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
        _ image: VerifiedImage, mapper: SourceCoordinateMapper, viewport: CGSize
    ) -> some View {
        ZStack(alignment: .topLeading) {
            Image(image.pixels, scale: 1, orientation: .up,
                  label: Text(accessibilityLabel))
                .resizable().interpolation(.high)
                .frame(width: mapper.imageSize.width, height: mapper.imageSize.height)
                .offset(x: mapper.imageOrigin.horizontal, y: mapper.imageOrigin.vertical)
                .allowsHitTesting(false)
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { location in
                    if review.annotating {
                        guard review.editable, let source = review.activeSource(frame),
                              let point = mapper.viewportToSource(.init(
                                  x: location.x,
                                  y: location.y
                              ))
                        else {
                            return
                        }
                        review.annotations.placePin(on: source, at: point)
                    } else {
                        onFlip?()
                    }
                }
                .gesture(
                    panGesture(mapper),
                    including: mapper.imageSize.width > viewport.width + 0.5
                        || mapper.imageSize.height > viewport.height + 0.5 ? .all : .subviews
                )
                .modifier(FlipAccessibilityAction(review: review, onFlip: onFlip))
        }
    }

    private struct FlipAccessibilityAction: ViewModifier {
        let review: VisualReview
        let onFlip: (() -> Void)?

        func body(content: Content) -> some View {
            if review.isBeforeAfter, let onFlip {
                content.accessibilityAction(
                    named: "Show \(review.frameIndex == 0 ? "After" : "Before")",
                    onFlip
                )
            } else {
                content
            }
        }
    }

    private var accessibilityLabel: String {
        guard review.isBeforeAfter, let pair = review.pair,
              let position = review.pairPosition
        else {
            return frame.attachment?.accessibleDescription ?? frame.label
        }
        return ["\(pair.name), \(frame.label), \(position.index) of \(position.total)",
                frame.attachment?.accessibleDescription]
            .compactMap(\.self).joined(separator: ". ")
    }

    private func panGesture(_ mapper: SourceCoordinateMapper) -> some Gesture {
        DragGesture(coordinateSpace: .named(canvas))
            .updating($dragStart) { drag, start, _ in
                let origin = start ?? mapper.viewportCenter
                start = origin
                review.focus = mapper.panning(
                    review.focus, from: origin,
                    by: ViewportPoint(x: drag.translation.width, y: drag.translation.height)
                )
            }
    }

    private func pinGesture(_ pin: AnchoredPin, _ mapper: SourceCoordinateMapper) -> some Gesture {
        DragGesture(coordinateSpace: .named(canvas)).updating($movingPin) { drag, moving, _ in
            moving = true
            let tap = ViewportPoint(x: drag.location.x, y: drag.location.y)
            if let point = mapper.viewportToSource(tap) {
                review.annotations.movePin(pin.number, to: point)
            }
        }
    }

    @ViewBuilder private func pinMarker(
        _ pin: AnchoredPin, mapper: SourceCoordinateMapper
    ) -> some View {
        let position = mapper.sourceToViewport(pin.point)
        if mapper.viewportToSource(position) != nil {
            Text("\(pin.number)")
                .font(.headline.monospacedDigit())
                .foregroundStyle(scheme == .dark ? Color.black : .white)
                .frame(width: 28, height: 28)
                .background(Color.meatbox, in: Circle())
                .overlay(Circle().stroke(.white, lineWidth: 2))
                .frame(width: Appearance.target, height: Appearance.target)
                .contentShape(Rectangle())
                .gesture(pinGesture(pin, mapper))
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
    var showChoices = true

    var body: some View {
        CandidatePicker(review: review, frame: frame)
        ForEach(showChoices ? frame.sources : [], id: \.key) { source in
            if let choice = review.choice(for: source) {
                ChoiceButton(review: review, choice: choice)
            }
        }
        if let source = review.activeSource(frame) {
            FrameNotes(review: review, source: source)
            #if os(macOS)
                .padding(.leading, 12)
            #endif
        }
    }
}

struct CandidatePicker: View {
    let review: VisualReview
    let frame: VisualFrame

    var body: some View {
        if frame.sources.count > 1 {
            Picker("Candidate", selection: Binding(
                get: { review.activeSource(frame)?.key },
                set: { key in
                    if let source = frame.sources.first(where: { $0.key == key }) {
                        review.annotations.inspect(source.candidateId)
                    }
                }
            )) {
                ForEach(frame.sources, id: \.key) { source in
                    Text(review.choice(for: source)?.displayLabel ?? "Option unavailable")
                        .tag(Optional(source.key))
                }
            }
            .pickerStyle(.menu)
        }
    }
}

private extension VisualSource {
    var key: Data {
        Data(candidateId.utf8)
    }
}

struct FrameNotes: View {
    let review: VisualReview
    let source: VisualSource

    var body: some View {
        let candidate = review.annotations.text(for: .candidate(source))
        if !candidate.isEmpty {
            HStack {
                Text(candidate)
                if review.editable {
                    Button("Remove", role: .destructive) {
                        review.annotations.removeCandidateNote(for: source)
                    }
                    .accessibilityLabel("Remove image note")
                }
            }
        }
        ForEach(review.annotations.pins(for: source), id: \.number) { pin in
            if review.editable {
                HStack {
                    noteButton("Pin \(pin.number) · \(pin.note ?? "Add note")",
                               target: .pin(pin.number))
                    Button("Remove", role: .destructive) {
                        review.annotations.removePin(pin.number)
                    }
                    .accessibilityLabel("Remove pin \(pin.number)")
                }
            } else if let note = pin.note {
                Text("Pin \(pin.number) · \(note)")
            }
        }
    }

    private func noteButton(_ title: String, target: VisualAnnotationStore.Editor) -> some View {
        Button {
            review.annotations.beginNoteEdit(for: target)
        } label: {
            Label(title, systemImage: "pencil")
                .fixedSize(horizontal: false, vertical: true)
                .frame(minHeight: Appearance.target)
        }.buttonStyle(ReaderButton(link: true))
    }
}
