import Foundation
@testable import MeatboxCore
import Testing

@Test func neverCompressComparisonColumns() {
    for (count, expected) in [0.0, 280, 572, 864, 1156].enumerated() {
        #expect(ComparisonLayout.requiredWidth(count: count) == expected)
    }
    #expect(ComparisonLayout.columns(count: 0, width: 1104) == 1)
    #expect(ComparisonLayout.columns(count: 1, width: 1104) == 1)
    #expect(ComparisonLayout.columns(count: 2, width: 571.99) == 1)
    #expect(ComparisonLayout.columns(count: 2, width: 572) == 2)
    #expect(ComparisonLayout.columns(count: 3, width: 863.99) == 1)
    #expect(ComparisonLayout.columns(count: 3, width: 864) == 3)
    #expect(ComparisonLayout.columns(count: 3, width: 1056) == 3)
    #expect(ComparisonLayout.columns(count: 4, width: 1155.99) == 1)
    #expect(ComparisonLayout.columns(count: 4, width: 1156) == 4)
    #expect(ComparisonLayout.columns(count: 4, width: 1200) == 4)
    #expect(ComparisonLayout.columns(count: 5, width: 4096) == 5)
}

@Test func comparisonHeightUsesAvailableSpaceWithinReadingLimits() {
    #expect(ComparisonLayout.wellHeight(available: 200, phone: false) == 240)
    #expect(ComparisonLayout.wellHeight(available: 800, phone: false) == 432)
    #expect(ComparisonLayout.wellHeight(available: 1200, phone: false) == 500)
    #expect(ComparisonLayout.wellHeight(available: 300, phone: true) == 220)
    #expect(ComparisonLayout.wellHeight(available: 800, phone: true) == 336)
    #expect(ComparisonLayout.wellHeight(available: 1200, phone: true) == 440)
}

@Test func pairImageGeometry() {
    #expect(ComparisonLayout.pairImageSize(containerWidth: 1920, aspectRatio: 1.6,
                                           availableHeight: nil, phone: false)
            == PixelSize(width: 800, height: 500))
    #expect(ComparisonLayout.pairImageSize(containerWidth: 1920, aspectRatio: 1.6,
                                           availableHeight: 450, phone: false)
            == PixelSize(width: 720, height: 450))
    #expect(ComparisonLayout.pairImageSize(containerWidth: 361, aspectRatio: 1.6,
                                           availableHeight: nil, phone: true)
            == PixelSize(width: 361, height: 225.625))
}

@Test func inspectorGeometryAndReadableZoom() {
    #expect(ComparisonLayout.macInspectorSize(
        source: PixelSize(width: 1440, height: 900),
        visible: PixelSize(width: 1920, height: 1000),
        chrome: PixelSize(width: 0, height: 112)
    ) == PixelSize(width: 1440, height: 952))
    #expect(ComparisonLayout.macInspectorSize(source: nil, visible: nil,
                                              chrome: PixelSize(width: 0, height: 0))
            == PixelSize(width: 1280, height: 840))
    #expect(ComparisonLayout.readableInspectZoom(
        source: PixelSize(width: 2880, height: 1800),
        viewport: PixelSize(width: 393, height: 663)
    ) > 1.6)
}

@Test(arguments: [
    (1920.0, 1.6, Optional(300.0), false, PixelSize(width: 480, height: 300)),
    (1920.0, 1.6, Optional(120.0), false, PixelSize(width: 320, height: 200)),
    (280.0, 1.6, Double?.none, false, PixelSize(width: 280, height: 175)),
    (1920.0, 4.0, Double?.none, false, PixelSize(width: 800, height: 200)),
    (800.0, 0.88, Double?.none, false, PixelSize(width: 492.8, height: 560)),
])
func pairImageGeometryTable(
    width: Double, ratio: Double, available: Double?, phone: Bool, expected: PixelSize
) {
    let result = ComparisonLayout.pairImageSize(containerWidth: width, aspectRatio: ratio,
                                                availableHeight: available, phone: phone)
    #expect(abs(result.width - expected.width) < 0.0001)
    #expect(abs(result.height - expected.height) < 0.0001)
}

@Test(arguments: [
    (PixelSize(width: 1440, height: 900), PixelSize(width: 1920, height: 1000),
     PixelSize(width: 0, height: 112), PixelSize(width: 1440, height: 952)),
    (PixelSize(width: 400, height: 300), PixelSize(width: 1920, height: 1000),
     PixelSize(width: 0, height: 0), PixelSize(width: 480, height: 540)),
    (PixelSize(width: 3840, height: 2160), PixelSize(width: 1920, height: 1000),
     PixelSize(width: 0, height: 112), PixelSize(width: 1872, height: 952)),
    (PixelSize(width: 400, height: 300), PixelSize(width: 400, height: 300),
     PixelSize(width: 0, height: 0), PixelSize(width: 352, height: 252)),
])
func inspectorGeometryTable(
    source: PixelSize, visible: PixelSize, chrome: PixelSize, expected: PixelSize
) {
    #expect(ComparisonLayout.macInspectorSize(source: source, visible: visible, chrome: chrome)
        == expected)
}

@Test(arguments: [
    (PixelSize(width: 1440, height: 900), PixelSize(width: 393, height: 663), 1.0),
    (PixelSize(width: 1440, height: 900), PixelSize(width: 375, height: 551), 1.0),
    (PixelSize(width: 1440, height: 900), PixelSize(width: 375, height: 500), 1.08),
    (PixelSize(width: 2880, height: 1800), PixelSize(width: 393, height: 663), 1.629),
    (PixelSize(width: 520, height: 590), PixelSize(width: 520, height: 590), 1.0),
])
func readableInspectZoomTable(source: PixelSize, viewport: PixelSize, expected: Double) {
    #expect(abs(ComparisonLayout.readableInspectZoom(source: source, viewport: viewport) - expected)
        < 0.002)
}

@Test(arguments: [0, 1, 2, 3, 4])
func comparisonOwnershipAndWidth(extra: Int) throws {
    let before = try image("before")
    let pair = ComparisonPair(id: "a", name: "Proof", beforeAttachmentId: before.id,
                              afterAttachmentId: nil, isException: false, exceptionSummary: nil)
    let others = try (0 ..< extra).map { try image("other-\($0)") }
    let text = try image("notes", type: "text/plain")
    let options = spec([choice("a", [before.id, text.id] + others.map(\.id)),
                        choice("b", [text.id])], pairs: [pair])
    let files = Evidence(declaredItemCount: nil, attachments: [before, text] + others)
    let card = try DecisionCardPresentation(request(options, files))
    let notes = try #require(card.evidence.choices.first { $0.id == text.id })
    #expect(notes.labels.count == 2)
    #expect(!card.evidence.comparisonIDs.contains(text.id))
    #expect(card.evidence.supplementary.isEmpty)
    for ear: CGFloat in [0, 10] {
        let size = card.attachedSize(ear: ear)
        #expect(size.body == .wide)
        #expect(size.width == [840 + 2 * ear, 904 + 2 * ear, 1104, 1104, 1104][extra])
        #expect(size.size(measuredHeight: 0).height == 480)
        #expect(size.size(measuredHeight: 1000).height == 1000)
    }
    let receipt = try DecisionCardPresentation(request(options, files, state: .answered))
    #expect(receipt.attachedSize(ear: 0).size(measuredHeight: 1000).height == 800)
}
