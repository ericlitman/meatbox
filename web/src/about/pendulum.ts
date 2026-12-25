import { MathUtils } from 'three'

const { sin, cos } = Math

export function createPendulum(length: number, damping: number, min: number, max: number) {
  let angle = 0
  let speed = 0
  return {
    angle: () => angle,
    update(dt: number, acceleration: number) {
      const pull = (acceleration * cos(angle) + 9.81 * sin(angle)) / length
      speed -= dt * (pull + damping * speed)
      const next = angle + speed * dt
      angle = MathUtils.clamp(next, min, max)
      if (angle !== next) speed *= -0.3
    },
  }
}
