import MeatboxCore
import Testing

struct ListScrollHoldTests {
    enum Input {
        case began, moved, ended, settled, reset
    }

    enum Expected {
        case idle, scrolling, waiting
    }

    @Test func transitions() {
        let cases: [[(Input, Expected)]] = [
            [(.began, .scrolling), (.moved, .scrolling), (.moved, .scrolling), (.ended, .idle)],
            [(.moved, .waiting), (.settled, .idle)],
            [(.moved, .waiting), (.moved, .waiting), (.settled, .idle), (.moved, .waiting)],
            [(.moved, .waiting), (.began, .scrolling), (.moved, .scrolling),
             (.settled, .scrolling), (.ended, .idle)],
            [(.began, .scrolling), (.settled, .scrolling), (.ended, .idle), (.settled, .idle)],
            [(.began, .scrolling), (.reset, .idle), (.moved, .waiting), (.reset, .idle)],
        ]
        for steps in cases {
            var hold = ListScrollHold()
            #expect(!hold.isScrolling)
            for (input, expected) in steps {
                var wait: Duration?
                switch input {
                case .began: hold.began()
                case .moved: wait = hold.moved()
                case .ended: hold.ended()
                case .settled: hold.settled()
                case .reset: hold.reset()
                }
                #expect(hold.isScrolling == (expected != .idle), "After \(input) in \(steps)")
                #expect(wait == (expected == .waiting ? .milliseconds(250) : nil),
                        "After \(input) in \(steps)")
            }
        }
    }
}
