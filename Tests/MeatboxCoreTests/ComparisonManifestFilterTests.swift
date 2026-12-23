@testable import MeatboxCore
import Testing

struct ComparisonFilterCase {
    let count: Int
    var exceptions: [Int] = []
    var missing: [Int] = []
    let showsFilter: Bool
    let visible: [Int]
}

@Test(arguments: [
    ComparisonFilterCase(count: 0, showsFilter: false, visible: []),
    ComparisonFilterCase(count: 2, showsFilter: false, visible: [0, 1]),
    ComparisonFilterCase(count: 4, showsFilter: false, visible: [0, 1, 2, 3]),
    ComparisonFilterCase(count: 2, exceptions: [0, 1], showsFilter: false, visible: [0, 1]),
    ComparisonFilterCase(count: 2, exceptions: [0], showsFilter: true, visible: [0]),
    ComparisonFilterCase(count: 2, missing: [0], showsFilter: true, visible: [0]),
    ComparisonFilterCase(count: 2, exceptions: [0], missing: [1], showsFilter: false,
                         visible: [0, 1]),
])
func comparisonManifestFilter(_ item: ComparisonFilterCase) throws {
    let sides = try (0 ..< item.count).map { index in
        try ["before", "after"].map {
            try image("\($0)-\(index)", missing: item.missing.contains(index))
        }
    }
    let pairs = sides.enumerated().map { index, side in
        ComparisonPair(id: "pair-\(index)", name: "Pair \(index)",
                       beforeAttachmentId: side[0].id, afterAttachmentId: side[1].id,
                       isException: item.exceptions.contains(index), exceptionSummary: nil)
    }
    let store = try annotations(
        spec([choice("approve", [])], pairs: pairs),
        Evidence(declaredItemCount: UInt32(item.count), attachments: sides.flatMap(\.self))
    )
    let manifest = try #require(store.manifest)
    #expect(manifest.showsExceptionsFilter == item.showsFilter)
    #expect(manifest.visiblePairs.map(\.id) == item.visible.map { "pair-\($0)" })
}
