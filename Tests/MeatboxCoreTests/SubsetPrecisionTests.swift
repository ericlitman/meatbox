import Foundation
@testable import MeatboxCore
import TearPBT
import Testing

private func quantity(_ value: String) throws -> MeasuredQuantity {
    let data = try JSONEncoder().encode(["unit": "GiB", "value": value])
    return try JSONDecoder().decode(MeasuredQuantity.self, from: data)
}

private func subset(
    _ gains: [String], baseline: String = "52.99", target: String = "75", bounded: Bool = true,
    maximumGain: String = "35.11"
) throws -> SubsetSpec {
    try SubsetSpec(
        measurementTime: Timestamp("2026-06-10T09:00:00Z"),
        baseline: quantity(baseline), target: quantity(target), maximumGain: quantity(maximumGain),
        maximumIsUpperBound: bounded, sharedBlocksNote: "Shared blocks may reduce actual gain.",
        exclusions: [], permittedAction: .recheck, items: gains.enumerated().map { index, value in
            try SubsetItem(id: String(index), paths: ["cache-\(index)"],
                           estimatedGain: quantity(value), survives: "Source", recovery: "Rebuild")
        }
    )
}

@Test func recheckOnly() throws {
    let spec = try subset(["35.11", "0.19"])
    let time = spec.measurementTime.date
    let empty = try SubsetCalculationEngine(spec, selected: [], now: time)
    #expect(empty.projection == "Up to 52.99 GiB")
    #expect(!empty.isStale && !empty.reachesTarget)
    #expect(empty.answer == SubsetAnswer(selectedItemIds: [], permittedAction: .recheck))
    let result = try SubsetCalculationEngine(spec, selected: ["0", "1"],
                                             now: time.addingTimeInterval(3600))
    #expect(result.gain == "35.11")
    #expect(result.projection == "Up to 88.10 GiB")
    #expect(result.reachesTarget && result.isStale)
    #expect(result.answer.selectedItemIds == ["0", "1"])
    #expect(result.answer.permittedAction == .recheck)
    #expect(throws: ContractError.self) {
        try SubsetCalculationEngine(spec, selected: ["stale"], now: time)
    }
}

@Test func signedMeasurements() throws {
    let spec = try subset(["-1.5", "0.25", "-0.75"], baseline: "-2", target: "-3.5")
    let time = spec.measurementTime.date
    let all = try SubsetCalculationEngine(spec, selected: ["0", "1", "2"], now: time)
    #expect(all.gain == "-2.00")
    #expect(all.projection == "Up to -4.00 GiB")
    #expect(!all.reachesTarget)
    let loss = try SubsetCalculationEngine(spec, selected: ["0"], now: time)
    #expect(loss.projection == "Up to -3.5 GiB")
    #expect(loss.reachesTarget)
    let gain = try SubsetCalculationEngine(spec, selected: ["1"], now: time)
    #expect(gain.projection == "Up to -1.75 GiB")
    #expect(gain.reachesTarget)
    let capped = try subset(["40", "-10"], baseline: "0", target: "30")
    let bounded = try SubsetCalculationEngine(capped, selected: ["0", "1"], now: time)
    #expect(bounded.gain == "30")
    #expect(bounded.projection == "Up to 30 GiB")
    #expect(try SubsetCalculationEngine(capped, selected: ["0"], now: time).gain == "35.11")
    #expect(try SubsetCalculationEngine(capped, selected: ["1"], now: time).projection
        == "Up to -10 GiB")
}

@Test func arbitraryScales() throws {
    let scales = Gen.tuple(.int(in: 1 ... 255), .int(in: 1 ... 255))
    try checkProperty(scales, seed: 22) { check, pair in
        let gains = [pair.0, pair.1].map { "0." + String(repeating: "0", count: $0 - 1) + "1" }
        var digits = [Int](repeating: 0, count: max(pair.0, pair.1))
        digits[pair.0 - 1] += 1
        digits[pair.1 - 1] += 1
        let expected = "1." + digits.map(String.init).joined()
        let spec = try subset(gains, baseline: "1", target: "1.1", bounded: false)
        let result = try SubsetCalculationEngine(spec, selected: ["0", "1"], now: Date())
        try check.assert(result.projection == "Estimated \(expected) GiB")
        try check.assert(result.reachesTarget == (digits[0] >= 1))
        try check.assert(result.answer.permittedAction == .recheck)
    }
}

@Test func extremeScaleAndCarry() throws {
    let tiny = "0." + String(repeating: "0", count: 254) + "1"
    let spec = try subset([tiny, "9223372036854775807", "0.01"],
                          baseline: "0.99", target: "9223372036854775807", bounded: false)
    let result = try SubsetCalculationEngine(spec, selected: ["0", "1", "2"], now: Date())
    #expect(result.projection == "Estimated 9223372036854775808\(tiny.dropFirst()) GiB")
    #expect(result.reachesTarget)
}

@Test func emptySelectionIgnoresNegativeMaximumGain() throws {
    let spec = try subset([], baseline: "10", target: "10", maximumGain: "-1")
    let empty = try SubsetCalculationEngine(spec, selected: [], now: spec.measurementTime.date)
    #expect(empty.projection == "Up to 10 GiB")
    #expect(empty.reachesTarget)
}
