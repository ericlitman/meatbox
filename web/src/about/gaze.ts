import * as T from 'three'
import type { Office } from '../scene/createScene'

const { lerp, randFloat, smoothstep } = T.MathUtils

function recurring(min: number, max: number, shape: (age: number) => number) {
  let age = Infinity
  let next = randFloat(min, max)
  return {
    update(dt: number) {
      age += dt
      next -= dt
      if (next > 0) return
      next = randFloat(min, max)
      age = 0
    },
    value: () => (age === Infinity ? 0 : shape(age)),
  }
}

const slowBlink = (age: number) => smoothstep(age, 0, 0.19) - smoothstep(age, 0.29, 0.72)
const narrowing = (age: number) => smoothstep(age, 0, 0.9) - smoothstep(age, 2.6, 3.7)
const tic = (age: number) => (age < 0.42 ? Math.max(0, Math.sin(age * 45)) : 0)

export function createGaze({ left, right, head }: Office['worker']) {
  const blink = recurring(2.6, 6.8, slowBlink)
  const squint = recurring(9, 21, narrowing)
  const twitch = recurring(6, 17, tic)
  return {
    update(dt: number) {
      for (const habit of [blink, squint, twitch]) habit.update(dt)
    },
    draw(time: number, glance: number) {
      const lowered = Math.max(0.24 * squint.value(), 0.34 * glance)
      for (const eye of [left, right]) {
        const tremor = eye === left ? 0.13 * twitch.value() : 0
        const rest = lerp(eye.lid.rotation.x, 1.47, 0.09 + lowered + tremor)
        eye.lid.rotation.x = lerp(rest, 1.47, blink.value())
        eye.pupil.position.y -= 0.017 * glance
        eye.pupil.position.x += 0.004 * glance
        eye.brow.position.y -= 0.006 * squint.value()
      }
      head.rotateX(0.05 * glance)
      head.rotateZ(0.021 * Math.sin(time * 0.31))
    },
  }
}
