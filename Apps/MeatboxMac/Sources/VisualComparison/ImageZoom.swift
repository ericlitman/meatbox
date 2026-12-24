import MeatboxCore
import SwiftUI

@MainActor @Observable
final class ImageZoom {
    private(set) var scale = 1.0
    var focus = NormalizedPoint.center
    var actualPixels = false
    var fill = false
    var dragging = false
    @ObservationIgnored var pinched = false

    func magnify(to value: Double) {
        if value.isFinite {
            scale = max(1, value)
        }
    }

    func reset() {
        scale = 1
        focus = .center
        actualPixels = false
    }

    func zoomIn() {
        magnify(to: scale * 2)
    }

    func zoomOut() {
        magnify(to: scale / 2)
        if scale == 1, !actualPixels {
            focus = .center
        }
    }

    func toggle() {
        if scale > 1 || actualPixels {
            reset()
        } else {
            scale = 2
        }
    }

    func mapper(
        sourceSize: PixelSize, orientation: ExifOrientation = .upright, viewport: CGSize,
        displayScale: Double, hasSourcePixels: Bool = true,
        fitMode: SourceCoordinateMapper.FitMode = .fit
    ) -> SourceCoordinateMapper? {
        let viewport = PixelSize(width: viewport.width, height: viewport.height)
        func mapper(panOffset: ViewportPoint) -> SourceCoordinateMapper? {
            SourceCoordinateMapper(
                sourcePixelSize: sourceSize, exifOrientation: orientation, viewportSize: viewport,
                fitMode: actualPixels && hasSourcePixels
                    ? .actualPixels(displayScale: displayScale) : fitMode,
                zoomScale: scale, panOffset: panOffset
            )
        }
        return mapper(panOffset: .zero).flatMap { centered in
            mapper(panOffset: SourceCoordinateMapper.clampedPanOffset(
                focus: focus, imageSize: centered.imageSize, viewportSize: viewport
            ))
        }
    }
}

struct ZoomPan: ViewModifier {
    let zoom: ImageZoom
    let mapper: SourceCoordinateMapper
    let viewport: CGSize
    var enabled = true
    @GestureState private var start: NormalizedPoint?

    func body(content: Content) -> some View {
        content
            .gesture(
                DragGesture().updating($start) { drag, start, _ in
                    let origin = start ?? mapper.viewportCenter
                    start = origin
                    zoom.focus = mapper.panning(
                        zoom.focus, from: origin,
                        by: ViewportPoint(x: drag.translation.width, y: drag.translation.height)
                    )
                },
                including: enabled && (mapper.imageSize.width > viewport.width + 0.5
                    || mapper.imageSize.height > viewport.height + 0.5) ? .all : .subviews
            )
            .onChange(of: start != nil) { _, active in zoom.dragging = active }
    }
}

struct ZoomGestures: ViewModifier {
    let zoom: ImageZoom
    var allowDoubleTap = true
    @State private var start: Double?

    func body(content: Content) -> some View {
        content
            .simultaneousGesture(MagnifyGesture().onChanged { value in
                let origin = start ?? zoom.scale
                start = origin
                zoom.pinched = true
                zoom.magnify(to: origin * value.magnification)
            }.onEnded { _ in start = nil })
            .simultaneousGesture(TapGesture(count: 2).onEnded { zoom.toggle() },
                                 including: allowDoubleTap ? .all : .subviews)
    }
}

struct AlternativeSwipeGesture: ViewModifier {
    let review: VisualReview
    @State private var claimed = false

    func body(content: Content) -> some View {
        content.simultaneousGesture(DragGesture(minimumDistance: 32).onChanged { _ in
            if review.zoom.dragging {
                claimed = true
            }
        }.onEnded { drag in
            defer { claimed = false }
            guard !review.isBeforeAfter,
                  !claimed, !review.zoom.dragging, review.zoom.scale == 1,
                  !review.zoom.actualPixels, !review.annotating,
                  abs(drag.translation.width) > abs(drag.translation.height) else { return }
            review.inspect(review.displayedIndex + (drag.translation.width < 0 ? 1 : -1))
        })
    }
}

extension View {
    func opensImage(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { contentShape(Rectangle()) }
            .buttonStyle(.plain)
            .accessibilityLabel(label)
            .environment(\.isEnabled, true)
    }
}
