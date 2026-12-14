import Foundation

public struct SubsetCalculationEngine: Sendable {
    public let rawSelectedGainSum: String
    public let gain: String
    public let projected: String
    public let projection: String
    public let reachesTarget: Bool
    public let isStale: Bool
    public let answer: SubsetAnswer

    public init(_ spec: SubsetSpec, selected: Set<String>, now: Date) throws {
        let ids = spec.items.map(\.id)
        let values = [spec.baseline, spec.target, spec.maximumGain]
            + spec.items.map(\.estimatedGain)
        guard Set(ids).count == ids.count, ids.allSatisfy(\.hasText),
              Array(selected).validSubset(of: ids),
              values.allSatisfy({ $0.unit == spec.baseline.unit })
        else { throw ContractError.invalid("subset") }

        let items = spec.items.filter { selected.contains($0.id) }
        let estimates = items.map(\.estimatedGain.value)
        let raw = estimates.map(ExactSum.init).reduce(ExactSum(), +)
        let maximum = ExactSum(spec.maximumGain.value)
        let bounded = spec.maximumIsUpperBound && !items.isEmpty ? min(raw, maximum) : raw
        let total = ExactSum(spec.baseline.value) + bounded
        rawSelectedGainSum = raw.text
        gain = bounded.text
        projected = total.text
        reachesTarget = total >= ExactSum(spec.target.value)
        isStale = spec.measurementTime.date < now
        let prefix = spec.maximumIsUpperBound ? "Up to" : "Estimated"
        projection = "\(prefix) \(total.text) \(spec.baseline.unit)"
        answer = SubsetAnswer(selectedItemIds: items.map(\.id), permittedAction: .recheck)
    }
}

private struct ExactSum: Comparable {
    private var negative = false
    private var digits: [UInt8] = [0]
    private var scale = 0

    init() {}

    init(_ value: DecimalAmount) {
        negative = value.unscaled < 0
        digits = value.stringValue.utf8.reversed().filter { $0 != 46 && $0 != 45 }.map { $0 - 48 }
        scale = Int(value.scale)
    }

    private func aligned(to places: Int) -> [UInt8] {
        Array(repeating: 0, count: places - scale) + digits
    }

    private static func significant(_ digits: [UInt8]) -> ArraySlice<UInt8> {
        digits[..<((digits.lastIndex { $0 != 0 } ?? -1) + 1)]
    }

    private static func smaller(_ left: [UInt8], _ right: [UInt8]) -> Bool {
        let left = significant(left)
        let right = significant(right)
        if left.count != right.count {
            return left.count < right.count
        }
        return left.reversed().lexicographicallyPrecedes(right.reversed())
    }

    private static func add(_ left: [UInt8], _ right: [UInt8]) -> [UInt8] {
        var sum: [UInt8] = []
        var carry: UInt8 = 0
        for index in 0 ..< max(left.count, right.count) {
            if index < left.count {
                carry += left[index]
            }
            if index < right.count {
                carry += right[index]
            }
            sum.append(carry % 10)
            carry /= 10
        }
        if carry > 0 {
            sum.append(carry)
        }
        return sum
    }

    private static func subtract(_ larger: [UInt8], _ other: [UInt8]) -> [UInt8] {
        var borrow: UInt8 = 0
        return larger.indices.map { index in
            let subtrahend = borrow + (index < other.count ? other[index] : 0)
            borrow = larger[index] < subtrahend ? 1 : 0
            return larger[index] + borrow * 10 - subtrahend
        }
    }

    static func + (lhs: Self, rhs: Self) -> Self {
        var sum = Self()
        sum.scale = max(lhs.scale, rhs.scale)
        let left = lhs.aligned(to: sum.scale)
        let right = rhs.aligned(to: sum.scale)
        if lhs.negative == rhs.negative {
            sum.digits = add(left, right)
            sum.negative = lhs.negative
        } else if smaller(left, right) {
            sum.digits = subtract(right, left)
            sum.negative = rhs.negative
        } else {
            sum.digits = subtract(left, right)
            sum.negative = lhs.negative && !significant(sum.digits).isEmpty
        }
        return sum
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        let places = max(lhs.scale, rhs.scale)
        let left = lhs.aligned(to: places)
        let right = rhs.aligned(to: places)
        if lhs.negative != rhs.negative {
            return lhs.negative
        }
        return lhs.negative ? smaller(right, left) : smaller(left, right)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        !(lhs < rhs || rhs < lhs)
    }

    var text: String {
        var trimmed = digits
        while trimmed.count > max(1, scale + 1), trimmed.last == 0 {
            trimmed.removeLast()
        }
        while trimmed.count <= scale {
            trimmed.append(0)
        }
        let value = (negative ? "-" : "") + trimmed.reversed().map(String.init).joined()
        guard scale != 0 else { return value }
        return "\(value.dropLast(scale)).\(value.suffix(scale))"
    }
}
