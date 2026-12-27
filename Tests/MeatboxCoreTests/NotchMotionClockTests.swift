import MeatboxCore
import Testing

struct NotchMotionClockTests {
    struct Case {
        var duration = 2.0
        var starts: [Double] = []
        var time = 100.0
        var elapsed: Double?
    }

    @Test func startsAtFirstFrame() {
        let cases = [
            Case(elapsed: 0),
            Case(starts: [100], elapsed: 0),
            Case(starts: [100], time: 101.5, elapsed: 1.5),
            Case(starts: [100, 101], time: 101.5, elapsed: 1.5),
            Case(starts: [100], time: 102, elapsed: nil),
            Case(starts: [100], time: 103, elapsed: nil),
            Case(duration: 0, elapsed: nil),
            Case(duration: 0, starts: [100], elapsed: nil),
        ]
        for example in cases {
            var clock = NotchMotionClock(duration: example.duration)
            for start in example.starts {
                clock.start(at: start)
            }
            #expect(clock.elapsed(at: example.time) == example.elapsed, "\(example)")
        }
    }
}
