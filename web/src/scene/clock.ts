import { emitCue } from './cues'
import type { createProps } from './props'

const division = -Math.PI / 30

export function createClock(hands: ReturnType<typeof createProps>) {
  let minute: 19 | 20 = 20
  let second = 48
  let fraction = 0
  let recoil = 0
  let ticking = false

  function draw() {
    const tick = ticking ? Math.sin(Math.PI * Math.min(1, fraction / 0.04)) * 0.13 : 0
    const bounce = Math.min(1, fraction / 0.19)
    const reading = minute + recoil * Math.sin(2 * Math.PI * bounce) * (1 - bounce) ** 2
    hands.secondHand.rotation.z = division * (second + tick)
    hands.minuteHand.rotation.z = division * reading
    hands.hourHand.rotation.z = division * (15 + reading / 12)
  }
  draw()

  return {
    setClock(m: 19 | 20, s: number) {
      minute = m
      second = Math.max(0, Math.min(59, Math.floor(s)))
      fraction = recoil = 0
      ticking = false
      draw()
    },
    update(dt: number) {
      fraction += dt
      if (fraction >= 1 - 1e-9) {
        fraction = Math.max(0, fraction - 1)
        ticking = true
        second = (second + 1) % 60
        recoil = 0
        emitCue('clockTick')
        if (second === 0) {
          minute = minute === 20 ? 19 : 20
          recoil = minute === 19 ? -0.48 : 0.48
          emitCue(minute === 19 ? 'clockSnapBack' : 'clockSnapForward')
        }
      }
      draw()
    },
    state: () => ({ clockMinute: minute, clockSecond: second }),
  }
}
