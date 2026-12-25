import * as T from 'three'
import type { createProps } from './props'
import type { createWater } from './water'

const { clamp, randFloat } = T.MathUtils
type Litter = ReturnType<typeof createWater>['litter']
type Chair = { x: number; z: number; speed: number }

const gravity = 9.81
const rolling = 5 / 7
const girth = 0.052
const bounce = 0.42
const tip = 0.22
const drag = 1.1
const stiction = 0.34

function body(cup: Litter[number]) {
  const { position: vertices } = cup.ball.geometry.attributes
  const seen = new Map<string, T.Vector3>()
  for (let i = 0; i < vertices.count; i++) {
    const point = new T.Vector3().fromBufferAttribute(vertices, i)
    seen.set(point.toArray().map((n) => n.toFixed(4)).join(), point)
  }
  const points = [...seen.values()]
  const inverse = new T.Quaternion()
  const down = new T.Vector3()
  function support(leanX: number, leanZ: number) {
    inverse.copy(cup.ball.quaternion).invert()
    down.set(-leanX, -1, -leanZ).normalize().applyQuaternion(inverse)
    let lowest = 0
    for (const point of points) lowest = Math.max(lowest, point.dot(down))
    return lowest
  }
  return {
    cup,
    support,
    velocity: new T.Vector3(),
    hop: 0,
    settle: cup.ball.position.y - support(0, 0),
  }
}

type Ball = ReturnType<typeof body>

export function rollingBall({ unit }: ReturnType<typeof createProps>, hit: () => void) {
  const bodies = new Map<Litter[number], Ball>()
  const solids = [
    { x: 0, z: 0, width: 0.95, depth: 0.44 },
    { x: unit.position.x, z: unit.position.z + 0.02, width: 0.205, depth: 0.215 },
    { x: 2.2, z: -5.1, width: 4.8, depth: 2 },
  ]
  const axis = new T.Vector3()
  const turn = new T.Quaternion()

  function rebound(ball: Ball, side: 'x' | 'z', outward: number) {
    const closing = -ball.velocity[side] * outward
    if (closing <= 0) return
    ball.velocity[side] *= -bounce
    if (closing > 0.45) hit()
  }

  function confine(ball: Ball) {
    const p = ball.cup.ball.position
    for (const [side, min, max] of [['x', -6.5, 7], ['z', -6.5, 7.9]] as const) {
      const inside = clamp(p[side], min + girth, max - girth)
      if (inside === p[side]) continue
      const outward = Math.sign(inside - p[side])
      p[side] = inside
      rebound(ball, side, outward)
    }
    for (const { x, z, width, depth } of solids) {
      const dx = width + girth - Math.abs(p.x - x)
      const dz = depth + girth - Math.abs(p.z - z)
      if (dx <= 0 || dz <= 0) continue
      const side = dx < dz ? 'x' : 'z'
      const outward = Math.sign(p[side] - (side === 'x' ? x : z)) || 1
      p[side] += outward * Math.min(dx, dz)
      rebound(ball, side, outward)
    }
  }

  function strike(ball: Ball, x: number, z: number, radius: number, speed: number) {
    const p = ball.cup.ball.position
    const dx = p.x - x
    const dz = p.z - z
    const distance = Math.hypot(dx, dz)
    const overlap = radius + girth - distance
    if (overlap <= 0 || !distance) return
    const nx = dx / distance
    const nz = dz / distance
    p.x += nx * overlap
    p.z += nz * overlap
    const closing = (speed - ball.velocity.x) * nx - ball.velocity.z * nz
    if (closing <= 0) return
    ball.velocity.x += nx * closing * (1 + bounce)
    ball.velocity.z += nz * closing * (1 + bounce)
    if (closing > 0.45) hit()
  }

  function collide(a: Ball, b: Ball) {
    const p = a.cup.ball.position
    const q = b.cup.ball.position
    const dx = q.x - p.x
    const dz = q.z - p.z
    const distance = Math.hypot(dx, dz)
    const overlap = 2 * girth - distance
    if (overlap <= 0 || !distance) return
    const nx = dx / distance
    const nz = dz / distance
    p.x -= (nx * overlap) / 2
    p.z -= (nz * overlap) / 2
    q.x += (nx * overlap) / 2
    q.z += (nz * overlap) / 2
    const closing = (a.velocity.x - b.velocity.x) * nx + (a.velocity.z - b.velocity.z) * nz
    if (closing <= 0) return
    const swap = (closing * (1 + bounce)) / 2
    a.velocity.x -= nx * swap
    a.velocity.z -= nz * swap
    b.velocity.x += nx * swap
    b.velocity.z += nz * swap
  }

  function roll(ball: Ball, dt: number, ax: number, az: number) {
    const { cup, support, velocity } = ball
    const p = cup.ball.position
    const slopeX = (support(-tip, 0) - support(tip, 0)) / (2 * tip * girth)
    const slopeZ = (support(0, -tip) - support(0, tip)) / (2 * tip * girth)
    const grounded = ball.hop === 0
    const fx = grounded ? rolling * (-ax - gravity * slopeX) : -ax
    const fz = grounded ? rolling * (-az - gravity * slopeZ) : -az
    const speed = Math.hypot(velocity.x, velocity.z)
    if (grounded && speed < 0.02 && Math.hypot(fx, fz) < stiction) {
      velocity.set(0, 0, 0)
      return
    }
    velocity.x += fx * dt
    velocity.z += fz * dt
    if (grounded) {
      const now = Math.hypot(velocity.x, velocity.z)
      const kept = Math.max(0, now - (stiction + drag * now) * dt) / (now || 1)
      velocity.x *= kept
      velocity.z *= kept
      const knock = Math.hypot(ax, az)
      if (knock > 11 && Math.random() < 9 * dt) velocity.y = randFloat(0.2, 0.035 * knock)
    }
    p.x += velocity.x * dt
    p.z += velocity.z * dt
    ball.hop = Math.max(0, ball.hop + velocity.y * dt)
    velocity.y = ball.hop ? velocity.y - gravity * dt : 0
    const moved = Math.hypot(velocity.x, velocity.z) * dt
    if (moved) {
      axis.set(velocity.z, 0, -velocity.x).normalize()
      cup.ball.quaternion.premultiply(turn.setFromAxisAngle(axis, moved / girth))
    }
    ball.settle *= Math.exp(-9 * dt)
    cup.strayed = true
  }

  return {
    update(dt: number, ax: number, az: number, litter: Litter, chair: Chair) {
      for (const cup of bodies.keys()) if (!litter.includes(cup)) bodies.delete(cup)
      const free = litter.filter((cup) => !cup.swept)
      for (const cup of free) if (!bodies.has(cup)) bodies.set(cup, body(cup))
      const balls = free.map((cup) => bodies.get(cup)!)
      for (const ball of balls) roll(ball, dt, ax, az)
      balls.forEach((ball, i) => {
        for (const other of balls.slice(i + 1)) collide(ball, other)
        if (!ball.cup.strayed) return
        strike(ball, chair.x, chair.z, 0.33, chair.speed)
        strike(ball, chair.x, chair.z + 0.42, 0.24, chair.speed)
        confine(ball)
        const { ball: mesh, shadow } = ball.cup
        mesh.position.y = ball.support(0, 0) + ball.settle + ball.hop
        shadow.position.set(mesh.position.x, 0.003, mesh.position.z)
        shadow.material.opacity = 0.8 * Math.exp(-9 * ball.hop)
      })
    },
  }
}
