import MeatboxCore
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
