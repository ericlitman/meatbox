import Foundation

public enum ComparisonAlignmentAnalyzer {
    public struct Item: Equatable, Sendable {
        public let label: String
        public let widthPx: UInt32
        public let heightPx: UInt32

        public init(label: String, widthPx: UInt32, heightPx: UInt32) {
            self.label = label
            self.widthPx = widthPx
            self.heightPx = heightPx
        }
    }

    public enum Alignment: Equatable, Sendable {
        case exactMatch
        case scaledSameAspect
        case mismatchedDimensions(details: [Item])
    }

    public static func analyze(_ items: [Item]) -> Alignment {
        guard let first = items.first else { return .exactMatch }
        guard items.allSatisfy({
            $0.widthPx > 0 && $0.heightPx > 0 &&
                UInt64($0.widthPx) * UInt64(first.heightPx)
                == UInt64($0.heightPx) * UInt64(first.widthPx)
        }) else { return .mismatchedDimensions(details: items) }
        return items.allSatisfy {
            $0.widthPx == first.widthPx && $0.heightPx == first.heightPx
        } ? .exactMatch : .scaledSameAspect
    }
}
