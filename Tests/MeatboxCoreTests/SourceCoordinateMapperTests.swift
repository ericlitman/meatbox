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
                .fill,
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

@Test func exifUsesTopLeftDisplayCoordinates() throws {
    let point = try NormalizedPoint(x: 0.125, y: 0.25)
    let expected = [(0.125, 0.25), (0.875, 0.25), (0.875, 0.75), (0.125, 0.75),
                    (0.25, 0.125), (0.75, 0.125), (0.75, 0.875), (0.25, 0.875)]
    for (orientation, pair) in zip(ExifOrientation.allCases, expected) {
        let display = orientation.displayPoint(fromRaw: point)
        #expect(display.horizontal == pair.0)
        #expect(display.vertical == pair.1)
        #expect(orientation.rawPoint(fromDisplay: display) == point)
        let size = PixelSize(width: 100, height: 50)
        let other = PixelSize(width: 50, height: 100)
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
    #expect(mapper(size, size, zoom: 8.1) == nil)
    let fit = try #require(mapper(size, size))
    #expect(fit.viewportToSource(.init(x: 119, y: 80)) == nil)
    #expect(fit.viewportToSource(.init(x: 120, y: 0))?.horizontal == 0)
    let zoomed = try #require(mapper(size, size, zoom: 8))
    #expect(zoomed.viewportToSource(.init(x: 160, y: 161)) == nil)
    #expect(zoomed.viewportToSource(.init(x: 160, y: 80))?.vertical == 0.5)
}
