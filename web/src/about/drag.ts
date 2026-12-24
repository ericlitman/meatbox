import * as T from 'three'

const metresPerPoint = 1 / 1500
const pause = 150
const smoothing = 22

export function createDrag(shove: (ax: number, az: number) => void) {
  const target = new T.Vector2()
  const velocity = new T.Vector2()
  let last: { x: number; y: number; time: number } | undefined
  let quiet = 0
  let moving = false
  return {
    moved(x: number, y: number, time: number) {
      const elapsed = time - (last?.time ?? -Infinity)
      if (last && elapsed < 4) return
      if (last && elapsed < pause) {
        target.set(x - last.x, y - last.y).multiplyScalar((metresPerPoint * 1000) / elapsed)
      }
      last = { x, y, time }
      quiet = 0
      moving = true
    },
    update(dt: number) {
      if (!moving) return
      quiet += dt
      if (quiet > 0.05) target.set(0, 0)
      const before = velocity.clone()
      velocity.lerp(target, 1 - Math.exp(-smoothing * dt))
      moving = quiet < 0.05 || velocity.length() > 0.001
      if (!moving) velocity.set(0, 0)
      const { x, y } = before.sub(velocity).divideScalar(-dt)
      shove(x, y)
      if (!moving) shove(0, 0)
    },
  }
}
