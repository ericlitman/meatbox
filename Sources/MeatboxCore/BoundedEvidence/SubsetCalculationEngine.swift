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
              values.allSatisfy({ $0.unit == spec.baseline.unit && $0.value.unscaled >= 0 })
        else { throw ContractError.invalid("subset") }

        let items = spec.items.filter { selected.contains($0.id) }
        let estimates = items.map(\.estimatedGain.value)
        let raw = estimates.map(ExactSum.init).reduce(ExactSum(), +)
        let maximum = ExactSum(spec.maximumGain.value)
        let bounded = spec.maximumIsUpperBound ? min(raw, maximum) : raw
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
    private var digits: [UInt8] = [0]
    private var scale = 0

    init() {}

    init(_ value: DecimalAmount) {
        digits = value.stringValue.utf8.reversed().filter { $0 != 46 }.map { $0 - 48 }
        scale = Int(value.scale)
    }

    private func aligned(to places: Int) -> [UInt8] {
        Array(repeating: 0, count: places - scale) + digits
    }

    static func + (lhs: Self, rhs: Self) -> Self {
        var sum = Self()
        sum.scale = max(lhs.scale, rhs.scale)
        let left = lhs.aligned(to: sum.scale)
        let right = rhs.aligned(to: sum.scale)
        sum.digits = []
        var carry: UInt8 = 0
        for index in 0 ..< max(left.count, right.count) {
            if index < left.count {
                carry += left[index]
            }
            if index < right.count {
                carry += right[index]
            }
            sum.digits.append(carry % 10)
            carry /= 10
        }
        if carry > 0 {
            sum.digits.append(carry)
        }
        return sum
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        let places = max(lhs.scale, rhs.scale)
        let left = lhs.aligned(to: places)
        let right = rhs.aligned(to: places)
        if left.count != right.count {
            return left.count < right.count
        }
        return left.reversed().lexicographicallyPrecedes(right.reversed())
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
        let value = trimmed.reversed().map(String.init).joined()
        guard scale != 0 else { return value }
        return "\(value.dropLast(scale)).\(value.suffix(scale))"
    }
}
