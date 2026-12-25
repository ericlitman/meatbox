import MeatboxCore
import SwiftUI

struct MarkArea: View {
    let review: VisualReview
    let frame: VisualFrame
    let mapper: SourceCoordinateMapper
    @GestureState private var drawing: ImageMark.Area?

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear.contentShape(Rectangle()).highPriorityGesture(gesture)
            if case let .box(box) = drawing {
                MarkOutline(box: box, mapper: mapper)
            }
        }
    }

    private var gesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .updating($drawing) { drag, drawing, _ in
                if drawing == nil {
                    review.zoom.pinched = false
                }
                drawing = area(drag)
            }
            .onEnded { drag in
                guard review.canMark, !review.zoom.pinched, let id = frame.attachment?.id,
                      let area = area(drag),
                      let number = review.annotations.placeMark(on: id, area: area)
                else { return }
                review.edit(mark: number)
            }
    }

    private func area(_ drag: DragGesture.Value) -> ImageMark.Area? {
        let start = ViewportPoint(x: drag.startLocation.x, y: drag.startLocation.y)
        let end = ViewportPoint(x: drag.location.x, y: drag.location.y)
        let distance = hypot(drag.translation.width, drag.translation.height)
        return mapper.markArea(from: start, to: distance < 12 ? start : end)
    }
}

struct MarkMarkers: View {
    let review: VisualReview
    let frame: VisualFrame
    let mapper: SourceCoordinateMapper
    let viewport: CGSize
    @GestureState private var moving: ImageMark.Area?

    var body: some View {
        let sent = review.sentMarks(on: frame)
        ForEach(sent.indices, id: \.self) { index in
            sentMarker(sent[index])
        }
        ForEach(review.marks(on: frame), id: \.number) { mark in
            if case let .box(box) = mark.area {
                MarkOutline(box: box, mapper: mapper)
            }
            let position = mapper.sourceToViewport(mark.area.anchor)
            if mapper.viewportToSource(position) != nil {
                marker(mark)
                    .position(x: inside(position.horizontal, viewport.width),
                              y: inside(position.vertical, viewport.height))
            }
        }
        .onChange(of: moving != nil) { _, active in review.zoom.dragging = active }
    }

    @ViewBuilder private func sentMarker(_ mark: ImageMark) -> some View {
        if case let .box(box) = mark.area {
            MarkOutline(box: box, mapper: mapper)
        }
        let position = mapper.sourceToViewport(mark.area.anchor)
        if mapper.viewportToSource(position) != nil {
            MarkerBadge(number: mark.number)
                .accessibilityLabel("Sent mark \(mark.number)")
                .accessibilityValue(mark.note)
                .position(x: inside(position.horizontal, viewport.width),
                          y: inside(position.vertical, viewport.height))
                .allowsHitTesting(false)
        }
    }

    private func inside(_ position: Double, _ length: Double) -> Double {
        min(length - MarkerBadge.radius, max(MarkerBadge.radius, position))
    }

    private func marker(_ mark: ImageMark) -> some View {
        MarkerBadge(number: mark.number)
            .onTapGesture { review.edit(mark: mark.number) }
            .gesture(DragGesture(coordinateSpace: .global).updating($moving) { drag, origin, _ in
                let start = origin ?? mark.area
                origin = start
                move(mark, from: start, by: drag.translation)
            })
            .modifier(MarkerActions(label: "Mark \(mark.number)", nudge: { deltaX, deltaY in
                move(mark, from: mark.area, by: CGSize(width: deltaX, height: deltaY))
            }, remove: { review.annotations.removeMark(mark.number) }))
            .accessibilityValue(mark.note)
            .accessibilityAddTraits(.isButton)
            .disabled(!review.editable)
    }

    private func move(_ mark: ImageMark, from start: ImageMark.Area, by translation: CGSize) {
        review.annotations.moveMark(mark.number, to: start.moved(
            x: translation.width / mapper.imageSize.width,
            y: translation.height / mapper.imageSize.height
        ))
    }
}

private struct MarkOutline: View {
    let box: NormalizedBox
    let mapper: SourceCoordinateMapper

    var body: some View {
        let origin = mapper.sourceToViewport(ImageMark.Area.box(box).anchor)
        Rectangle().fill(Color.meatbox.opacity(0.15))
            .overlay { Rectangle().strokeBorder(Color.meatbox, lineWidth: 2) }
            .frame(width: box.width * mapper.imageSize.width,
                   height: box.height * mapper.imageSize.height)
            .offset(x: origin.horizontal, y: origin.vertical)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

struct MarkerBadge: View {
    static let radius = 15.0

    let number: UInt32
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Text("\(number)")
            .font(.headline.monospacedDigit())
            .foregroundStyle(scheme == .dark ? Color.black : .white)
            .frame(width: 28, height: 28)
            .background(Color.meatbox, in: Circle())
            .overlay(Circle().stroke(.white, lineWidth: 2))
            .frame(width: Appearance.target, height: Appearance.target)
            .contentShape(Rectangle())
    }
}

struct MarkerActions: ViewModifier {
    let label: String
    let nudge: (Double, Double) -> Void
    let remove: () -> Void

    func body(content: Content) -> some View {
        content
            .accessibilityLabel(label)
            .accessibilityActions { actions }
            .contextMenu { actions }
    }

    @ViewBuilder private var actions: some View {
        Button("Move left") { nudge(-1, 0) }
        Button("Move right") { nudge(1, 0) }
        Button("Move up") { nudge(0, -1) }
        Button("Move down") { nudge(0, 1) }
        Button("Remove", action: remove)
    }
}
