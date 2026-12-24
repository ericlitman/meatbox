import MeatboxCore
import Testing

struct NotchHoverTests {
    enum Input {
        case pointer(UInt32?, overBody: Bool = false, ready: Bool = true)
        case elapsed, elapsedDetached, reset
    }

    @Test func transitions() {
        let dwell = NotchHover.Effect.wait(.milliseconds(220))
        let exit = NotchHover.Effect.wait(.milliseconds(180))
        let enter = Input.pointer(1)
        let leave = Input.pointer(nil)
        let blocked = Input.pointer(1, ready: false)
        let body = Input.pointer(nil, overBody: true, ready: false)
        let other = Input.pointer(2)
        let cases: [[(Input, NotchHover.Effect)]] = [
            [(enter, dwell), (leave, .cancel), (.elapsed, .none)],
            [(enter, dwell), (enter, .none), (.elapsed, .expand(1)), (enter, .none)],
            [(enter, dwell), (blocked, .cancel), (.elapsed, .none)],
            [(blocked, .none), (enter, .none), (leave, .none), (enter, dwell)],
            [(enter, dwell), (.elapsed, .expand(1)), (body, .none), (leave, exit),
             (body, .cancel), (.elapsed, .none)],
            [(enter, dwell), (.elapsed, .expand(1)), (leave, exit), (leave, .none),
             (.elapsed, .dismiss)],
            [(enter, dwell), (.elapsed, .expand(1)), (other, exit), (.elapsed, .dismiss),
             (other, .none)],
            [(enter, dwell), (other, dwell), (.elapsed, .expand(2))],
            [(enter, dwell), (.elapsed, .expand(1)), (.reset, .none), (enter, .none),
             (leave, .none), (enter, dwell)],
            [(enter, dwell), (.elapsedDetached, .raise), (enter, .none), (leave, .none),
             (.elapsedDetached, .none), (enter, dwell)],
        ]
        for steps in cases {
            var hover = NotchHover()
            for (input, expected) in steps {
                let effect: NotchHover.Effect
                switch input {
                case let .pointer(zone, overBody, ready):
                    effect = hover.pointer(zone: zone, overBody: overBody, ready: ready)
                case .elapsed:
                    effect = hover.elapsed(detached: false)
                case .elapsedDetached:
                    effect = hover.elapsed(detached: true)
                case .reset:
                    hover.reset()
                    effect = .none
                }
                #expect(effect == expected, "After \(input) in \(steps)")
            }
        }
    }
}
