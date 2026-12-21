import * as T from 'three'
import { emitCue } from './cues'

const { clamp, randFloatSpread } = T.MathUtils
export const nose = -0.196
export const tail = 0.196
export const wingStart = 0.119
export const halfSpan = 0.152
const radius = Math.hypot(tail, halfSpan)
const contactRange = radius + 0.17

function sample(foot: T.Group, previous: T.Vector3 | undefined, dt: number) {
  const center = foot.localToWorld(new T.Vector3(0, 0, 0.04))
  const axis = foot.getWorldDirection(new T.Vector3())
  const velocity = center.clone().sub(previous ?? center).divideScalar(dt)
  return { foot, center, axis, velocity }
}

type Shoe = ReturnType<typeof sample>

export function trackShoes() {
  const previous = new Map<T.Group, T.Vector3>()
  return (feet: T.Group[], dt: number) => {
    const shoes = feet.map((foot) => sample(foot, previous.get(foot), dt))
    previous.clear()
    for (const { foot, center } of shoes) previous.set(foot, center)
    return shoes.filter((shoe) => shoe.center.y < 0.16)
  }
}

function overlaps(plane: T.Mesh, { center, axis }: Shoe) {
  const dx = center.x - plane.position.x
  const dz = center.z - plane.position.z
  if (dx * dx + dz * dz > contactRange ** 2) return false
  const cos = Math.cos(plane.rotation.y)
  const sin = Math.sin(plane.rotation.y)
  const x = dx * cos - dz * sin
  const z = dx * sin + dz * cos
  const toeX = axis.x * cos - axis.z * sin
  const toeZ = axis.x * sin + axis.z * cos

  function separated(u: number, v: number) {
    const center = x * u + z * v
    const length = 0.141 * Math.abs(toeX * u + toeZ * v)
    const width = 0.07 * Math.abs(toeZ * u - toeX * v)
    const tip = nose * u
    const wing = halfSpan * Math.abs(v)
    const edge = wingStart * u
    const back = tail * u
    return (
      center - length - width > Math.max(tip, Math.max(edge, back) + wing) ||
      center + length + width < Math.min(tip, Math.min(edge, back) - wing)
    )
  }
  return !(
    separated(toeX, toeZ) ||
    separated(toeZ, -toeX) ||
    separated(1, 0) ||
    separated(0, 1) ||
    separated(-halfSpan, wingStart - nose) ||
    separated(-halfSpan, nose - wingStart)
  )
}

function confine(p: T.Vector3, velocity: T.Vector3) {
  function limit(axis: 'x' | 'z', min: number, max: number) {
    const value = clamp(p[axis], min + radius, max - radius)
    if (value === p[axis]) return
    p[axis] = value
    velocity[axis] *= -0.32
  }
  limit('x', -6.5, 7)
  limit('z', -3.1, 7.9)
  const dx = 0.98 + radius - Math.abs(p.x)
  const dz = 0.46 + radius - Math.abs(p.z)
  if (dx <= 0 || dz <= 0) return
  if (dx < dz) limit('x', p.x > 0 ? 0.98 : -6.5, p.x > 0 ? 7 : -0.98)
  else limit('z', p.z > 0 ? 0.46 : -3.1, p.z > 0 ? 7.9 : -0.46)
}

export function floorMotion(plane: T.Mesh, shadow: T.Mesh<T.PlaneGeometry, T.MeshBasicMaterial>) {
  const p = plane.position
  const velocity = new T.Vector3()
  const push = new T.Vector3()
  let spin = 0
  let hop = 0
  let squash = 0
  let pressing = false
  let contact: T.Group | undefined
  let sweeping = false

  function launch(speed: number, height: number) {
    velocity.copy(push).multiplyScalar(speed)
    velocity.y = height
    spin = (Math.random() < 0.5 ? -1 : 1) * speed * 3.8
    emitCue('paperKick')
  }

  function collide(shoes: Shoe[], dt: number) {
    const shoe = shoes.find((s) => overlaps(plane, s))
    if (!shoe) {
      if (pressing) launch(1.17, 0.27)
      pressing = false
      const last = shoes.find((s) => s.foot === contact)
      if (!last || last.center.distanceTo(p) > contactRange) contact = undefined
      return
    }
    const { center, velocity: v, axis } = shoe
    const speed = Math.hypot(v.x, v.z)
    const first = contact !== shoe.foot
    if (first) {
      pressing = false
      push.set(v.x, 0, v.z)
      if (speed < 0.2) push.set(axis.x, 0, axis.z)
      push.normalize().applyAxisAngle(T.Object3D.DEFAULT_UP, randFloatSpread(0.6))
      const closing = (p.x - center.x) * v.x + (p.z - center.z) * v.z
      if (speed > 0.55 && closing > 0 && v.y > -0.24) {
        const impulse = clamp(speed * 1.25, 1.43, 3.9)
        p.addScaledVector(push, impulse * dt)
        launch(impulse, 0.61)
      } else {
        pressing = true
        push.addScaledVector(p.clone().sub(center).setY(0).normalize(), 0.78).normalize()
        emitCue('paperCrush')
      }
    }
    contact = shoe.foot
    if (pressing || (!first && center.y < 0.123)) {
      squash = 1
      hop = velocity.y = 0
      if (pressing) {
        velocity.setScalar(0)
        spin = 0
      }
    }
  }

  function update(dt: number, shoes: Shoe[]) {
    if (sweeping) return
    collide(shoes, dt)
    if (!contact && !spin && !velocity.lengthSq()) return
    p.x += velocity.x * dt
    p.z += velocity.z * dt
    confine(p, velocity)
    hop = Math.max(0, hop + velocity.y * dt - 4.905 * dt * dt)
    velocity.y = hop ? velocity.y - 9.81 * dt : 0
    plane.rotation.y += spin * dt
    if (!hop) {
      const speed = velocity.length()
      velocity.setLength(Math.max(0, speed - 3.85 * dt))
      spin = Math.sign(spin) * Math.max(0, Math.abs(spin) - 13 * dt)
    }
    const thickness = 1 - 0.976 * squash
    plane.scale.y = thickness
    plane.rotation.z = 0.154 * thickness + hop * 2.6
    plane.rotation.x = hop * 4.1
    p.y = 0.0013 + 0.031 * thickness + hop
    shadow.position.set(p.x, 0.001, p.z)
    shadow.rotation.set(-Math.PI / 2, plane.rotation.y, 0, 'YXZ')
    shadow.scale.y = 1 + 0.21 * squash
    shadow.material.opacity = (0.46 - 0.17 * squash) * Math.exp(-14 * hop)
  }

  return {
    update,
    sweep() {
      sweeping = true
    },
  }
}
