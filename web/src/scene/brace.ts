import * as T from 'three'
import type { createCharacter, HandPose } from './character'
import { emitCue } from './cues'
import { desktop } from './desk'
import { pageY } from './paper'
import { poseHands } from './performance'
import type { Pose } from './ritual'
import { spring, type Sound } from './spring'

const { clamp, damp, lerp, smoothstep } = T.MathUtils
const { PI, sin, cos, sign } = Math
const up = new T.Vector3(0, 1, 0)

const uneasy = 1.4
const calm = 0.5
const breakingLoad = 8
const breakingStrain = 1.7
const armReach = 0.575
const rolledBack = 2.28
const chairTravel = 0.248
const halfBody = 0.75
const exitFriction = 2
const facing = 1
const strideLength = 0.44
const pullIn = 0.42

const edge = {
  left: [0.335, desktop + 0.007, -0.487, -0.1, 0.62],
  right: [-0.335, desktop + 0.007, -0.487, 0.1, 0.62],
} satisfies Record<string, HandPose>
const knuckles = -0.52
const thigh = {
  left: [0.173, 0.655, 0.247, -0.14, 0.18],
  right: [-0.173, 0.655, 0.247, 0.14, 0.18],
} satisfies Record<string, HandPose>

type Side = keyof typeof edge
type Ride = 'seated' | 'thrown' | 'gone' | 'returning'

export const stampAtRest = (pose: Pose) => pose.depth === 0 && pose.stamp[1] - pageY < 1e-6

const handsFree = (pose: Pose) => pose.palmUp === 0 && pose.drawer === 0 && stampAtRest(pose)

export function createBrace(
  worker: ReturnType<typeof createCharacter>,
  camera: T.Camera,
  pose: Pose,
  sound: Sound,
) {
  const { root, swivel, torso, neck, head, leftLeg, rightLeg } = worker
  const soles = ([leftLeg, rightLeg] as const).map((leg, i) => {
    const side = i ? -1 : 1
    const { hip, knee, foot } = leg
    const thighEnd = knee.position
    const ankle = foot.position
    return {
      side,
      ...leg,
      flat: foot.rotation.clone(),
      across: thighEnd.x + ankle.x,
      upper: Math.hypot(thighEnd.y, thighEnd.z),
      lower: Math.hypot(ankle.y, ankle.z),
      crook: T.MathUtils.euclideanModulo(
        Math.atan2(ankle.z, ankle.y) - Math.atan2(thighEnd.z, thighEnd.y),
        2 * PI,
      ),
      rest: new T.Vector3(
        hip.position.x + thighEnd.x + ankle.x,
        worker.pelvis.position.y + 0.002 + thighEnd.y + ankle.y,
        thighEnd.z + ankle.z,
      ),
    }
  })

  const lurch = { x: spring(9, 0.34), z: spring(9, 0.4) }
  const bob = { x: spring(15, 0.2), z: spring(15, 0.2) }
  const lean = { x: 0, z: 0 }
  const pull = { x: 0, z: 0 }
  const grip = { left: 0, right: 0 }
  let unrest = 0
  let quiet = 0
  let strain = 0
  let poise = 0
  let holding = false
  let ride: Ride = 'seated'
  let age = 0
  let x = 0
  let speed = 0
  let back = 0
  let yaw = 0
  let lap = 0
  let air = 0
  let direction = 1
  let exit = 0
  let start = 0
  let travelled = 0
  let steps = 0

  const seatDepth = (rolled: number) => -0.65 - chairTravel * lerp(pose.chair, rolledBack, rolled)

  function frameEdge(side: number) {
    camera.updateMatrixWorld()
    const point = new T.Vector3()
    let distance = 0.6
    while (distance < 5.8) {
      point.set(side * (distance - halfBody), 1, seatDepth(1)).project(camera)
      if (side * point.x > 1) break
      distance += 0.05
    }
    return distance
  }

  function lose() {
    direction = -sign(pull.x) || (Math.random() < 0.5 ? -1 : 1)
    exit = frameEdge(direction)
    ride = 'thrown'
    age = strain = 0
    emitCue('chairCreak')
    emitCue('chairRoll')
  }

  function track(distance: number) {
    const along = distance - Math.abs(start)
    const corner = 0.12
    const turning = clamp(along, -corner, corner)
    const inward = Math.max(along, (turning + corner) ** 2 / (4 * corner))
    const depth = seatDepth(0) - seatDepth(1)
    return {
      x: sign(start) * Math.max(0, inward - along),
      z: seatDepth(1) + clamp(inward, 0, depth),
      yaw: -sign(start) * facing * (1 - smoothstep(along, -0.7, -0.02)),
    }
  }

  function roll(dt: number, ax: number) {
    age += dt
    const before = speed
    if (ride === 'seated') {
      speed += (-0.34 * ax * Math.min(grip.left, grip.right) - 49 * x - 6.4 * speed) * dt
      x += speed * dt
      if (!holding && Math.abs(x) < 1e-4) x = speed = 0
    } else if (ride === 'thrown') {
      back = Math.max(back, smoothstep(age, 0, 0.3))
      air = Math.min(1, age / 0.22)
      yaw = damp(yaw, -direction * facing, 5 * back ** 2, dt)
      lap = Math.max(lap, smoothstep(age, 0.42, 0.95))
      const left = exit - direction * x
      const needed = Math.sqrt(2 * exitFriction * Math.max(0, left)) + 1.5
      if (age > 0.09) {
        speed += (direction * speed < needed ? 17 * direction : -exitFriction * direction) * dt
      }
      x += speed * dt
      sound('chairRoll', 0.7)
      if (left <= 0) {
        ride = 'gone'
        age = 0
      }
    } else if (ride === 'gone') {
      speed = damp(speed, 0, 7, dt)
      x += speed * dt
      lap = Math.min(1, lap + dt * 2)
      air = Math.max(0, air - dt * 4)
      yaw = damp(yaw, -direction * facing, 6, dt)
      if (unrest > uneasy) age = 0
      if (age > 1.05) {
        ride = 'returning'
        start = x
        travelled = steps = speed = 0
        sound('chairCreak', 1)
      }
    } else {
      const total = Math.abs(start) + seatDepth(0) - seatDepth(1)
      const stroke = (2 * travelled) / strideLength
      const pace = Math.min(1.12, 0.5 + age * 0.9, 0.34 + 1.9 * (total - travelled))
      const last = x
      const heave = 1 + 0.62 * cos(2 * PI * (stroke - 0.62))
      travelled = Math.min(total, travelled + pace * heave * dt)
      const at = track(travelled)
      x = at.x
      yaw = at.yaw
      back = clamp((seatDepth(0) - at.z) / (seatDepth(0) - seatDepth(1)), 0, 1)
      speed = (x - last) / dt
      lap = smoothstep(total - travelled, 0.02, pullIn)
      if (Math.floor(stroke) > steps) {
        steps = Math.floor(stroke)
        emitCue('footstep')
      }
      sound('chairRoll', 0.95)
      if (travelled === total) {
        ride = 'seated'
        x = speed = back = yaw = lap = quiet = 0
        emitCue('chairCreak')
      }
    }
    return clamp((speed - before) / dt, -16, 16)
  }

  function clutch(dt: number, steady: boolean) {
    const free = handsFree(pose)
    const tense = ride !== 'seated' || !steady
    const target = { left: tense || quiet < 0.95, right: tense || quiet < 1.6 }
    grip.left = clamp(grip.left + (target.left ? dt / 0.17 : -dt / 0.62), 0, 1)
    if (free) grip.right = clamp(grip.right + (target.right ? dt / 0.2 : -dt / 0.68), 0, 1)
    if (ride === 'seated' && !grip.left && !grip.right) holding = false
  }

  function update(dt: number, ax: number, az: number, atDesk: boolean) {
    const strength = Math.hypot(ax, az)
    unrest = damp(unrest, strength, strength > unrest ? 34 : 5, dt)
    const steady = unrest < calm
    quiet = steady ? quiet + dt : 0
    if (!holding && atDesk && unrest > uneasy) {
      holding = true
      sound('chairCreak', 1.4)
    }
    poise = damp(poise, holding || atDesk ? 1 : 0, 9, dt)
    pull.x = damp(pull.x, ax, 12, dt)
    pull.z = damp(pull.z, az, 12, dt)

    const chairPush = roll(dt, ax)
    if (holding) {
      clutch(dt, steady)
      if (ride === 'seated' && unrest > 9) sound('chairCreak', 1.3)
      strain += Math.max(0, strength - breakingLoad) * dt
      strain *= Math.exp(-1.1 * dt)
      const gripped = grip.left === 1 && grip.right === 1
      if (gripped && (ride === 'seated' || ride === 'returning') && strain > breakingStrain) lose()
    } else strain = 0

    const firm = Math.min(grip.left, grip.right) * (ride === 'seated' ? 1 : 0)
    const give = lerp(0.0135, 0.0095, firm)
    lurch.x.update(-give * (ax + chairPush), dt)
    lurch.z.update(-give * az, dt)
    lean.x = damp(lean.x, firm * clamp(pull.x * 0.019, -0.2, 0.2), 5, dt)
    lean.z = damp(lean.z, firm * (0.07 + clamp(pull.z * 0.012, -0.1, 0.1)), 5, dt)
    bob.x.update(-0.006 * (ax + chairPush), dt)
    bob.z.update(-0.006 * az, dt)
  }

  function seat(): Pose {
    if (!x && !back) return pose
    return { ...pose, slide: pose.slide + x, chair: lerp(pose.chair, rolledBack, back) }
  }

  function footprint(index: number, home: T.Vector3) {
    const { rest, side } = soles[index]
    if (ride === 'seated') return rest.clone().add(home)
    if (ride === 'returning') {
      const beat = travelled / strideLength + index / 2
      const count = Math.floor(beat)
      const swing = clamp((beat - count) / 0.42, 0, 1)
      const total = Math.abs(start) + seatDepth(0) - seatDepth(1)
      const reach = (count + smoothstep(swing, 0, 1) - index / 2 - 0.29) * strideLength
      const at = track(clamp(reach, 0, total))
      const plant = rest.clone().applyAxisAngle(up, at.yaw)
      plant.x += at.x
      plant.z += at.z + 0.035
      plant.y += 0.055 * sin(PI * swing)
      return plant.lerp(home.clone().add(rest), 1 - smoothstep(total - travelled, 0, 0.24))
    }
    const kick = new T.Vector3(side * 0.03, 0.075, 0.05).multiplyScalar(air)
    if (index) kick.y *= 0.55
    return root.localToWorld(kick.add(rest))
  }

  function plantFeet(home: T.Vector3) {
    soles.forEach((sole, index) => {
      const { hip, knee, foot, side, flat, across, upper, lower, crook } = sole
      const goal = root.worldToLocal(footprint(index, home))
      const dx = goal.x - hip.position.x
      const dz = goal.z
      const drop = goal.y - worker.pelvis.position.y - hip.position.y
      const forward = Math.sqrt(Math.max(0.01, dx * dx + dz * dz - across * across))
      const splay = Math.atan2(dx, dz) - Math.atan2(across, forward)
      const span = clamp(Math.hypot(forward, drop), 0.12, upper + lower - 0.002)
      const bend = Math.acos(
        clamp((span ** 2 - upper ** 2 - lower ** 2) / (2 * upper * lower), -1, 1),
      )
      const flex = bend - crook
      const kneeAt = new T.Vector2(knee.position.y, knee.position.z)
      const c = cos(flex)
      const s = sin(flex)
      const shin = foot.position
      const reachY = kneeAt.x + shin.y * c - shin.z * s
      const reachZ = kneeAt.y + shin.y * s + shin.z * c
      const swing = Math.atan2(forward, drop) - Math.atan2(reachZ, reachY)
      hip.rotation.set(Math.atan2(sin(swing), cos(swing)), splay, 0, 'YXZ')
      knee.rotation.x = flex
      const heading = new T.Quaternion().setFromAxisAngle(up, yaw + flat.y)
      foot.quaternion.copy(knee.getWorldQuaternion(new T.Quaternion()).invert()).multiply(heading)
      foot.rotateX(0.16 * air * (side > 0 ? 1 : 0.4))
    })
  }

  function standFeet() {
    for (const { hip, foot, flat } of soles) {
      hip.rotation.y = foot.rotation.z = 0
      foot.rotation.y = flat.y
    }
  }

  function placeHand(name: Side) {
    const held = smoothstep(grip[name], 0, 1)
    if (!held) return
    const side = name === 'right' ? -1 : 1
    const from = pose[name]
    const to = edge[name]
    const rest = thigh[name]
    const shoulder = side < 0 ? worker.rightShoulder : worker.leftShoulder
    const away = smoothstep(held, 0, 0.72)
    const target = new T.Vector3(
      lerp(from[0], to[0], away),
      lerp(from[1], to[1], smoothstep(held, 0.22, 1)) + 0.06 * sin(PI * held),
      lerp(from[2], to[2], away),
    )
    target.lerp(root.localToWorld(new T.Vector3(rest[0], rest[1], rest[2])), lap)
    target.y += 0.09 * sin(PI * lap)
    const origin = shoulder.getWorldPosition(new T.Vector3())
    const axis = target.sub(origin).clampLength(0, armReach).clone()
    target.add(origin)
    const slack = Math.sqrt(Math.max(0.0025, 0.296 ** 2 - axis.lengthSq() / 4))
    const elbow = new T.Vector3(side * 0.86, -0.3, -0.6).applyAxisAngle(up, yaw)
    elbow.addScaledVector(axis, -elbow.dot(axis) / axis.lengthSq()).setLength(slack)
    elbow.add(origin).addScaledVector(axis, 0.5)
    elbow.lerp(root.localToWorld(new T.Vector3(side * 0.262, 0.77, 0.02)), lap)
    const palm = new T.Quaternion().setFromEuler(new T.Euler(knuckles, to[3], 0, 'YXZ'))
    palm.slerp(new T.Quaternion().setFromEuler(new T.Euler(0.12, rest[3] + yaw, 0, 'YXZ')), lap)
    const curl = lerp(lerp(from[4], to[4], held), rest[4], lap)
    const reach = side < 0 ? worker.reachRight : worker.reachLeft
    reach([...target.toArray(), from[3], curl], 0, palm, elbow, held)
  }

  function draw() {
    if (!holding && poise < 0.01) return standFeet()
    const gaze = head.getWorldQuaternion(new T.Quaternion())
    const home = new T.Vector3(pose.slide, 0, seatDepth(0) + 0.035)
    root.rotation.y += yaw
    swivel.rotation.y += yaw
    if (x || back || ride !== 'seated') plantFeet(home)
    else standFeet()

    const sx = poise * clamp(lurch.x.value() + lean.x, -0.3, 0.3)
    const sz = poise * clamp(lurch.z.value() + lean.z, -0.22, 0.2)
    const across = sx * cos(yaw) - sz * sin(yaw)
    const forward = sx * sin(yaw) + sz * cos(yaw)
    torso.rotation.z -= across
    torso.rotation.x += forward
    neck.rotation.z += 0.45 * across
    neck.rotation.x -= 0.3 * forward
    const tension = Math.max(grip.left, grip.right) * (1 - lap)
    worker.leftShoulder.position.y += 0.016 * tension
    worker.rightShoulder.position.y += 0.016 * tension

    const knock = new T.Euler(poise * bob.z.value(), 0, -poise * bob.x.value())
    const inverse = neck.getWorldQuaternion(new T.Quaternion()).invert()
    gaze.premultiply(new T.Quaternion().setFromEuler(knock))
    head.quaternion.copy(inverse.multiply(gaze))

    poseHands(worker, pose)
    placeHand('left')
    placeHand('right')
  }

  return {
    update,
    seat,
    draw,
    holding: () => holding,
    chair: () => ({ x: pose.slide + x, z: seatDepth(back), speed: ride === 'seated' ? 0 : speed }),
  }
}
