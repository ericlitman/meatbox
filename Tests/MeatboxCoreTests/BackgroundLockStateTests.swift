@testable import MeatboxCore
import Testing

struct BackgroundLockStateCase: Sendable, CustomTestStringConvertible {
    let name: String
    let initial: BackgroundLockState
    let action: Action
    let expectedResult: Bool?
    let expected: BackgroundLockState

    enum Action: Sendable {
        case admit(hasAssertion: Bool)
        case beginExpiration
        case leave
        case rearm
    }

    var testDescription: String {
        name
    }
}

struct BackgroundLockStateTests {
    static let cases: [BackgroundLockStateCase] = [
        BackgroundLockStateCase(
            name: "admit valid assertion when open",
            initial: BackgroundLockState(),
            action: .admit(hasAssertion: true),
            expectedResult: true,
            expected: BackgroundLockState(phase: .open, activeSections: 1)
        ),
        BackgroundLockStateCase(
            name: "refuse invalid assertion without poisoning gate",
            initial: BackgroundLockState(),
            action: .admit(hasAssertion: false),
            expectedResult: false,
            expected: BackgroundLockState(phase: .open, activeSections: 0)
        ),
        BackgroundLockStateCase(
            name: "admit nested section when open",
            initial: BackgroundLockState(phase: .open, activeSections: 1),
            action: .admit(hasAssertion: true),
            expectedResult: true,
            expected: BackgroundLockState(phase: .open, activeSections: 2)
        ),
        BackgroundLockStateCase(
            name: "expire with no active sections suspends immediately",
            initial: BackgroundLockState(),
            action: .beginExpiration,
            expectedResult: false,
            expected: BackgroundLockState(phase: .suspended, activeSections: 0)
        ),
        BackgroundLockStateCase(
            name: "expire with active section enters expiring drain",
            initial: BackgroundLockState(phase: .open, activeSections: 1),
            action: .beginExpiration,
            expectedResult: true,
            expected: BackgroundLockState(phase: .expiring, activeSections: 1)
        ),
        BackgroundLockStateCase(
            name: "refuse admission while expiring",
            initial: BackgroundLockState(phase: .expiring, activeSections: 1),
            action: .admit(hasAssertion: true),
            expectedResult: false,
            expected: BackgroundLockState(phase: .expiring, activeSections: 1)
        ),
        BackgroundLockStateCase(
            name: "refuse admission while suspended",
            initial: BackgroundLockState(phase: .suspended, activeSections: 0),
            action: .admit(hasAssertion: true),
            expectedResult: false,
            expected: BackgroundLockState(phase: .suspended, activeSections: 0)
        ),
        BackgroundLockStateCase(
            name: "inner nested leave keeps expiring until outer leaves",
            initial: BackgroundLockState(phase: .expiring, activeSections: 2),
            action: .leave,
            expectedResult: false,
            expected: BackgroundLockState(phase: .expiring, activeSections: 1)
        ),
        BackgroundLockStateCase(
            name: "final leave during expiring transitions to suspended",
            initial: BackgroundLockState(phase: .expiring, activeSections: 1),
            action: .leave,
            expectedResult: true,
            expected: BackgroundLockState(phase: .suspended, activeSections: 0)
        ),
        BackgroundLockStateCase(
            name: "rearm from suspended reopens admission",
            initial: BackgroundLockState(phase: .suspended, activeSections: 0),
            action: .rearm,
            expectedResult: nil,
            expected: BackgroundLockState(phase: .open, activeSections: 0)
        ),
        BackgroundLockStateCase(
            name: "rearm during expiring schedules reopen after drain",
            initial: BackgroundLockState(phase: .expiring, activeSections: 1),
            action: .rearm,
            expectedResult: nil,
            expected: BackgroundLockState(phase: .expiring, activeSections: 1,
                                          rearmAfterDrain: true)
        ),
        BackgroundLockStateCase(
            name: "final leave after queued rearm reopens directly",
            initial: BackgroundLockState(phase: .expiring, activeSections: 1,
                                         rearmAfterDrain: true),
            action: .leave,
            expectedResult: true,
            expected: BackgroundLockState(phase: .open, activeSections: 0, rearmAfterDrain: false)
        ),
        BackgroundLockStateCase(
            name: "second expiration clears queued rearm",
            initial: BackgroundLockState(phase: .expiring, activeSections: 1,
                                         rearmAfterDrain: true),
            action: .beginExpiration,
            expectedResult: true,
            expected: BackgroundLockState(phase: .expiring, activeSections: 1,
                                          rearmAfterDrain: false)
        ),
    ]

    @Test(arguments: cases)
    func transitions(_ row: BackgroundLockStateCase) {
        var state = row.initial
        let actual: Bool?
        switch row.action {
        case let .admit(hasAssertion): actual = state.admit(hasAssertion: hasAssertion)
        case .beginExpiration: actual = state.beginExpiration()
        case .leave: actual = state.leave()
        case .rearm:
            state.rearm()
            actual = nil
        }
        #expect(actual == row.expectedResult)
        #expect(state == row.expected)
        #expect(state.allowsAdmission == (state.phase == .open))
        #expect(state.shouldAbortWaitingLock == (state.phase != .open))
    }
}
