import MeatboxCore
import TearPBT
import Testing

@Test func visiblePinsRoundTripAcrossDisplays() throws {
    let samples = Gen.tuple(.int(in: 1 ... 8192), .int(in: 1 ... 8192))
    try checkProperty(samples) { context, sample in
        let width = Double(sample.0)
        let height = Double(sample.1)
        let viewport = PixelSize(width: 200 + width / 4, height: 150 + height / 4)
        let left = Double(sample.0 % 400) / 1000
        let top = Double(sample.1 % 400) / 1000
        let crop = NormalizedCrop(x: left, y: top, width: 0.55, height: 0.47)
        let center = try NormalizedPoint(x: left + 0.275, y: top + 0.235)
        let pan = ViewportPoint(x: width / 13 - 90, y: height / 15 - 60)
        let zoom = 1 + Double(sample.1 % 701) / 100
        for orientation in ExifOrientation.allCases {
            let modes: [SourceCoordinateMapper.FitMode] = [
                .fit,
                .fill(minimumScale: 0.6),
                .actualPixels(displayScale: 2),
            ]
            for mode in modes {
                let mapper = try #require(SourceCoordinateMapper(
                    sourcePixelSize: PixelSize(width: width, height: height),
                    exifOrientation: orientation, cropRectNormalized: crop, viewportSize: viewport,
                    fitMode: mode, zoomScale: zoom, panOffset: pan
                ))
                let point = try NormalizedPoint(
                    x: center.horizontal + min(0.12, 10 / mapper.imageSize.width),
                    y: center.vertical - min(0.16, 10 / mapper.imageSize.height)
                )
                let tap = mapper.sourceToViewport(point)
                let result = try #require(mapper.viewportToSource(tap))
                try context.assert(abs(result.horizontal - point.horizontal) < 1e-9)
                try context.assert(abs(result.vertical - point.vertical) < 1e-9)
                try context.assert(mapper.viewportToSource(.init(x: -1, y: tap.vertical)) == nil)
                let outside = try NormalizedPoint(x: left + 0.56, y: top)
                try context.assert(mapper.viewportToSource(mapper.sourceToViewport(outside)) == nil)
            }
        }
    }
}

@Test func exifTransposesOnlyRotatedOrientations() {
    let size = PixelSize(width: 100, height: 50)
    let other = PixelSize(width: 50, height: 100)
    #expect(ExifOrientation.allCases.count == 8)
    for orientation in ExifOrientation.allCases {
        #expect(orientation.orientedSize(size) == (orientation.rawValue > 4 ? other : size))
    }
}

@Test func clippedPointsAndDegenerateImagesAreRejected() throws {
    let size = PixelSize(width: 320, height: 160)
    let empty = PixelSize(width: 0, height: 10)
    let crop = NormalizedCrop(x: 0, y: 0, width: 0.5, height: 0)
    func mapper(
        _ source: PixelSize, _ viewport: PixelSize, _ crop: NormalizedCrop = .full, zoom: Double = 1
    ) -> SourceCoordinateMapper? {
        SourceCoordinateMapper(sourcePixelSize: source, exifOrientation: .right,
                               cropRectNormalized: crop, viewportSize: viewport, zoomScale: zoom)
    }
    #expect(mapper(size, empty) == nil)
    #expect(mapper(empty, size) == nil)
    #expect(mapper(size, size, crop) == nil)
    for zoom in [0, -1, .infinity, .nan] {
        #expect(mapper(size, size, zoom: zoom) == nil)
    }
    #expect(mapper(size, size, zoom: 64) != nil)
    let fit = try #require(mapper(size, size))
    #expect(fit.viewportToSource(.init(x: 119, y: 80)) == nil)
    #expect(fit.viewportToSource(.init(x: 120, y: 0))?.horizontal == 0)
    let zoomed = try #require(mapper(size, size, zoom: 8))
    #expect(zoomed.viewportToSource(.init(x: 160, y: 161)) == nil)
    #expect(zoomed.viewportToSource(.init(x: 160, y: 80))?.vertical == 0.5)
}

private let square = PixelSize(width: 320, height: 320)
private let aspects = [
    PixelSize(width: 1000, height: 1000),
    PixelSize(width: 1000, height: 100),
    PixelSize(width: 100, height: 1000),
]
private let corners = [0.0, 0.5, 1.0].flatMap { horizontal in
    [0.0, 0.5, 1.0].map { NormalizedPoint(clampingX: horizontal, y: $0) }
}

private func focused(
    _ source: PixelSize, zoom: Double, focus: NormalizedPoint
) throws -> SourceCoordinateMapper {
    let fitted = try #require(SourceCoordinateMapper(
        sourcePixelSize: source, exifOrientation: .upright, viewportSize: square, zoomScale: zoom
    ))
    let pan = SourceCoordinateMapper.clampedPanOffset(
        focus: focus, imageSize: fitted.imageSize, viewportSize: square
    )
    return try #require(SourceCoordinateMapper(
        sourcePixelSize: source, exifOrientation: .upright, viewportSize: square,
        zoomScale: zoom, panOffset: pan
    ))
}

private func showsImage(_ mapper: SourceCoordinateMapper) -> Bool {
    func axis(_ origin: Double, _ image: Double, _ viewport: Double) -> Bool {
        image <= viewport ? abs(origin - (viewport - image) / 2) < 1e-9
            : origin <= 1e-9 && origin + image >= viewport - 1e-9
    }
    return axis(mapper.imageOrigin.horizontal, mapper.imageSize.width, square.width)
        && axis(mapper.imageOrigin.vertical, mapper.imageSize.height, square.height)
}

@Test func fittedImagesIgnoreFocus() throws {
    for source in aspects {
        for focus in corners {
            let fitted = try #require(SourceCoordinateMapper(
                sourcePixelSize: source, exifOrientation: .upright, viewportSize: square
            ))
            let pan = SourceCoordinateMapper.clampedPanOffset(
                focus: focus, imageSize: fitted.imageSize, viewportSize: square
            )
            #expect(pan == .zero)
        }
    }
}

@Test func extremeFocusKeepsZoomedImageCoveringViewport() throws {
    for zoom in [2.0, 8, 64] {
        for focus in corners {
            let mapper = try focused(PixelSize(width: 1000, height: 1000), zoom: zoom, focus: focus)
            #expect(mapper.imageOrigin.horizontal <= 0 && mapper.imageOrigin.vertical <= 0)
            #expect(mapper.imageOrigin.horizontal + mapper.imageSize.width >= square.width)
            #expect(mapper.imageOrigin.vertical + mapper.imageSize.height >= square.height)
        }
    }
}

@Test func sharedFocusKeepsEveryAspectVisible() throws {
    for zoom in [1.0, 2, 4, 16] {
        for focus in corners {
            let squareImage = try focused(PixelSize(width: 1000, height: 1000), zoom: zoom,
                                          focus: focus)
            let wide = try focused(PixelSize(width: 1000, height: 100), zoom: zoom, focus: focus)
            #expect(showsImage(squareImage))
            #expect(showsImage(wide))
        }
    }
}

@Test func letterboxedDragKeepsSharedFocusOnFittedAxis() throws {
    let viewport = PixelSize(width: 320, height: 320)
    let focus = try NormalizedPoint(x: 0.5, y: 0.25)
    let centered = try #require(SourceCoordinateMapper(
        sourcePixelSize: PixelSize(width: 1000, height: 100), exifOrientation: .upright,
        viewportSize: viewport, zoomScale: 2
    ))
    let wide = try #require(SourceCoordinateMapper(
        sourcePixelSize: PixelSize(width: 1000, height: 100), exifOrientation: .upright,
        viewportSize: viewport, zoomScale: 2,
        panOffset: SourceCoordinateMapper.clampedPanOffset(
            focus: focus, imageSize: centered.imageSize, viewportSize: viewport
        )
    ))
    let start = wide.viewportCenter
    #expect(start.vertical == 0.5)
    for translation in [ViewportPoint(x: -64, y: 0), ViewportPoint(x: -64, y: 12)] {
        let panned = wide.panning(focus, from: start, by: translation)
        #expect(abs(panned.horizontal - 0.6) < 1e-9)
        #expect(panned.vertical == 0.25)
    }
    #expect(wide.panning(focus, from: start, by: .zero) == focus)
}

@Test func dragBackToStartRestoresStartOnPannableAxis() throws {
    let mapper = try focused(PixelSize(width: 1000, height: 1000), zoom: 2,
                             focus: NormalizedPoint(x: 0.5, y: 0.5))
    let start = mapper.viewportCenter
    let down = mapper.panning(start, from: start, by: ViewportPoint(x: 0, y: 64))
    #expect(abs(down.vertical - (start.vertical - 64 / mapper.imageSize.height)) < 1e-9)
    let across = mapper.panning(down, from: start, by: ViewportPoint(x: -64, y: 0))
    #expect(across.vertical == start.vertical)
    #expect(abs(across.horizontal - (start.horizontal + 64 / mapper.imageSize.width)) < 1e-9)

    let shared = try NormalizedPoint(x: 0.5, y: 0.25)
    let wide = try focused(PixelSize(width: 1000, height: 100), zoom: 2, focus: shared)
    let panned = wide.panning(shared, from: wide.viewportCenter, by: ViewportPoint(x: -64, y: 0))
    #expect(panned.vertical == shared.vertical)
}

@Test func inspectionKeepsTheSameSourcePointAcrossColumnAndPhoneWidths() throws {
    let source = PixelSize(width: 2400, height: 1600)
    let focus = try NormalizedPoint(x: 0.42, y: 0.6)
    for scale in [1.0, 2, 3] {
        for width in [344.0, 358, 1056] {
            let viewport = PixelSize(width: width - 16, height: 300)
            let mapper = try #require(SourceCoordinateMapper(
                sourcePixelSize: source, exifOrientation: .right, viewportSize: viewport,
                fitMode: .actualPixels(displayScale: scale)
            ))
            #expect(abs(mapper.imageSize.width - source.height / scale) < 1e-9)
            let pan = SourceCoordinateMapper.clampedPanOffset(
                focus: focus, imageSize: mapper.imageSize, viewportSize: viewport
            )
            let moved = try #require(SourceCoordinateMapper(
                sourcePixelSize: source, exifOrientation: .right, viewportSize: viewport,
                fitMode: .actualPixels(displayScale: scale), panOffset: pan
            ))
            let point = try #require(moved.viewportToSource(moved.sourceToViewport(focus)))
            #expect(abs(point.horizontal - focus.horizontal) < 1e-9)
            #expect(abs(point.vertical - focus.vertical) < 1e-9)
        }
    }
}

private struct Drag {
    let start: ViewportPoint
    let end: ViewportPoint

    init(_ startX: Double, _ startY: Double, _ endX: Double, _ endY: Double) {
        start = ViewportPoint(x: startX, y: startY)
        end = ViewportPoint(x: endX, y: endY)
    }
}

@Test func dragsMarkTheDisplayedImage() throws {
    let wide = PixelSize(width: 1000, height: 500)
    let fit = try focused(wide, zoom: 1, focus: .center)
    let zoomed = try focused(wide, zoom: 2, focus: .center)
    let panned = try focused(wide, zoom: 2, focus: NormalizedPoint(clampingX: 0, y: 0.5))
    func box(
        _ left: Double, _ top: Double, _ width: Double, _ height: Double
    ) throws -> ImageMark.Area {
        try .box(NormalizedBox(x: left, y: top, width: width, height: height))
    }
    let area = try box(0.25, 0.25, 0.5, 0.5)
    let spot = ImageMark.Area.point(NormalizedPoint(clampingX: 0.25, y: 0.25))
    func check(
        _ name: String, _ mapper: SourceCoordinateMapper, _ drag: Drag, _ want: ImageMark.Area?
    ) {
        #expect(mapper.markArea(from: drag.start, to: drag.end) == want, "\(name)")
    }
    check("down right", fit, Drag(80, 120, 240, 200), area)
    check("up left", fit, Drag(240, 200, 80, 120), area)
    check("down left", fit, Drag(240, 120, 80, 200), area)
    check("up right", fit, Drag(80, 200, 240, 120), area)
    try check("past the image", fit, Drag(160, 160, 900, 900), box(0.5, 0.5, 0.5, 0.5))
    try check("before the image", fit, Drag(160, 160, -90, 0), box(0, 0, 0.5, 0.5))
    check("starts off the image", fit, Drag(80, 40, 240, 200), nil)
    check("no movement", fit, Drag(80, 120, 80, 120), spot)
    check("no height", fit, Drag(80, 120, 240, 120), spot)
    check("no width", fit, Drag(80, 120, 80, 200), spot)
    check("zoomed", zoomed, Drag(0, 80, 320, 240), area)
    try check("zoomed past the view", zoomed, Drag(160, 160, 900, 200), box(0.5, 0.5, 0.25, 0.125))
    try check("panned", panned, Drag(160, 80, 480, 240), box(0.25, 0.25, 0.25, 0.5))
    let card = try #require(SourceCoordinateMapper(
        sourcePixelSize: PixelSize(width: 2880, height: 1800), exifOrientation: .upright,
        viewportSize: PixelSize(width: 372, height: 232.5)
    ))
    let corner = area.moved(x: -1, y: -1).anchor
    #expect(card.viewportToSource(card.sourceToViewport(corner)) == corner)
}
