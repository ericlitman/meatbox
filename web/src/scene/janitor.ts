import * as T from 'three'
import type { createAirplane } from './airplane'
import { emitCue } from './cues'
import { box, contact, curve, cylinder, joint, material, sculpt } from './model'
import { beat, behind, hallway, turn, walk, type Stop } from './visitorMotion'
import type { VisitorRig } from './visitorRig'
import type { createWater } from './water'

const { PI, sin } = Math
const { lerp, smoothstep } = T.MathUtils
const rubber = material(0x24282b)
const chrome = material(0x9b9d99, { metalness: 0.54, roughness: 0.34 })

function dustpan(group: T.Group) {
  const handle = joint(group, 'dustpan')
  cylinder(handle, chrome, [0, 0.537, 0], 0.014, 0.818)
  cylinder(handle, rubber, [0, 0.921, 0], 0.023, 0.18)
  const pivot = joint(handle, 'pivot')
  const hood = material(0x3a484f)
  for (const side of [-1, 1]) {
    const x = side * 0.178
    curve(
      handle,
      chrome,
      [
        [0, 0.161, 0],
        [x * 0.88, 0.124, 0],
        [x, 0.095, 0],
        [x, 0, 0],
      ],
      0.009,
    )
    cylinder(handle, rubber, [x, 0, 0], 0.028, 0.032).rotation.z = PI / 2
    box(pivot, hood, [x * 0.928, -0.006, 0.032], [0.014, 0.153, 0.249], 0.006)
  }
  box(pivot, hood, [0, -0.074, 0], [0.345, 0.016, 0.309], 0.007)
  box(pivot, hood, [0, -0.004, 0.148], [0.345, 0.149, 0.022], 0.009)
  box(pivot, hood, [0, 0.063, 0.038], [0.344, 0.024, 0.236], 0.01)
  box(pivot, rubber, [0, -0.078, -0.163], [0.353, 0.009, 0.055], 0.004)
  const shadow = contact(group, [0, 0.002, 0], 0.62, 0.56, 0.6)
  return { handle, pivot, shadow }
}

function broom(group: T.Group) {
  const stick = joint(group, 'broom')
  const wood = material(0xb18a61)
  cylinder(stick, wood, [0, 0.79, 0], 0.015, 1.35)
  cylinder(stick, rubber, [0, 1.428, 0], 0.02, 0.105)
  const brush = joint(group, 'brush')
  sculpt(brush, material(0x6b5844), [
    [0, 0.152, 0.043],
    [0.09, 0.123, 0.032],
    [0.116, 0.09, 0.023],
  ])
  box(brush, wood, [0, 0.119, 0], [0.258, 0.046, 0.078], 0.012)
  cylinder(brush, chrome, [0, 0.151, 0], 0.027, 0.074, 0.035)
  const fibre = material(0x9e805c)
  for (let i = -15; i <= 15; i++) {
    const strand = box(brush, fibre, [0.009 * i, 0.048, 0.035], [0.004, 0.097, 0.01])
    strand.rotation.set(-0.125, 0, i * 0.017)
  }
  return { stick, brush }
}

type Debris = {
  mesh: T.Mesh
  shadow: T.Mesh
  flat: boolean
  readonly loose: boolean
  sweep?(): void
  collect(): void
}

const coolerReach = -1.95
const frontRoute: Stop[] = [...hallway, [-1.97, -0.83], [-1.66, 1.14]]

function approachRoute([x, z]: Stop) {
  if (x < -1.2) return hallway
  return z > 0 ? frontRoute : behind
}

function sweepAngle({ x, z }: T.Vector3) {
  if (z > 7.13 || (Math.abs(x) < 1.23 && z < 0)) return -2.35
  if (x < -5.84 || (x > 0 && x < 1.78 && Math.abs(z) < 0.71)) return PI / 2
  if (x > 6.41 || (x < 0 && x > -1.78 && Math.abs(z) < 0.71)) return -0.82
  return 0
}

export function createJanitor(
  rig: VisitorRig,
  water: ReturnType<typeof createWater>,
  airplanes: ReturnType<typeof createAirplane>,
) {
  const { pose, world, grip, root } = rig
  const { handle, pivot, shadow } = dustpan(rig.group)
  const { stick, brush } = broom(rig.group)
  const pan = new T.Vector3()
  const bristles = new T.Vector3()
  let planted = 0
  let working = 0
  let direction = 0
  const up = new T.Vector3(0, 1, 0)
  function draw() {
    const lift = 1 - planted
    handle.position.copy(world(-0.355, 0.31, 0.449)).lerp(pan, working)
    handle.position.y = 0.083 + 0.226 * lift
    handle.rotation.y = lerp(root.rotation.y - PI / 2, 0.57 + direction, working)
    pivot.rotation.x = (PI / 2) * lift
    shadow.position.set(handle.position.x, 0.003, handle.position.z)
    shadow.material.opacity = 0.66 * planted
    grip(-1, handle.position.clone().addScaledVector(up, 0.849), 1, 0, 1.51)
    const idle = world(0.31, 0.134, 0.259 + 0.06 * pose.stride)
    brush.position.copy(idle).lerp(bristles, working)
    brush.rotation.y = handle.rotation.y
    const hand = world(0.286, 1.046, 0.206)
    hand.x += working * 0.37 * (bristles.x - hand.x)
    hand.z += working * 0.42 * (bristles.z - hand.z)
    const socket = brush.position.clone().addScaledVector(up, 0.139)
    const axis = hand.clone().sub(socket).normalize()
    stick.quaternion.setFromUnitVectors(up, axis)
    stick.position.copy(socket).addScaledVector(axis, -0.139)
    grip(1, hand)
  }

  function* perform() {
    const pending: Debris[] = [
      ...water.litter.map((cup) => ({
        mesh: cup.ball,
        shadow: cup.shadow,
        flat: false,
        get loose() {
          return cup.strayed && cup.ball.position.z > coolerReach
        },
        sweep: () => {
          cup.swept = true
        },
        collect: () => water.collect(cup),
      })),
      ...airplanes.wreckage.map((craft) => ({
        mesh: craft.plane,
        shadow: craft.shadow,
        flat: true,
        loose: true,
        sweep: craft.sweep,
        collect: () => airplanes.collect(craft),
      })),
    ].sort((a, b) => a.mesh.position.x - b.mesh.position.x)
    let stop: Stop | undefined
    let route = hallway
    do {
      const seed = pending.shift()
      const center = seed?.mesh.position ?? new T.Vector3(0.96, 0.04, -2.22)
      const cluster = [seed]
      const together = ({ loose, mesh }: Debris) =>
        !seed?.loose && !loose &&
        Math.abs(mesh.position.x - center.x) < 0.235 &&
        Math.abs(mesh.position.z - center.z) < 0.35
      while (pending.length && together(pending[0])) cluster.push(pending.shift())
      cluster.sort((a, b) => (b?.mesh.position.z ?? 0) - (a?.mesh.position.z ?? 0))
      let spots = cluster.map((item) => item?.mesh.position ?? center)
      const offset = (x: number, z: number) => new T.Vector3(x, 0, z).applyAxisAngle(up, direction)
      function approach(): Stop {
        direction = seed?.loose ? sweepAngle(center) : 0
        const at = offset(-0.412, 0.41).add(center)
        return [at.x, seed?.loose ? at.z : Math.min(-1.61, spots[0].z + 0.41)]
      }
      const next = approach()
      const path = approachRoute(next)
      if (!stop) {
        yield* walk(rig, 'enter', [...path, next], { enter: true })
      } else if (path === route) {
        yield* walk(rig, 'reposition', [stop, next], { speed: 0.51 })
      } else {
        const out = route.slice(hallway.length).reverse()
        const back = path.slice(hallway.length)
        yield* walk(rig, 'reposition', [stop, ...out, ...back, next])
      }
      stop = next
      for (const item of [...cluster]) {
        if (!item || item === seed || together(item)) continue
        cluster.splice(cluster.indexOf(item), 1)
        pending.push(item)
        pending.sort((a, b) => a.mesh.position.x - b.mesh.position.x)
      }
      spots = cluster.map((item) => item?.mesh.position ?? center)
      for (const item of cluster) item?.sweep?.()
      const target = approach()
      if (Math.hypot(target[0] - stop[0], target[1] - stop[1]) > 0.14) {
        yield* walk(rig, 'followPaper', [stop, target])
        stop = target
      }
      route = approachRoute(stop)
      yield turn(rig, 1.97 + direction, 0.38)
      const x = (center.x + Math.max(...spots.map((p) => p.x))) / 2
      pan.set(x, 0.083, spots[0].z).add(offset(0.185, 0.329))
      const behindPaper = offset(-0.058, -0.088)
      bristles.copy(spots[0]).add(behindPaper)
      bristles.y = 0.097
      yield beat('dustpanSet', 0.77, (t) => {
        working = smoothstep(t, 0, 0.75)
        planted = smoothstep(t, 0.17, 1)
        pose.bend = 0.183 * t
        pose.nod = 0.37 * t
      })
      emitCue('dustpanSet')
      for (const [i, item] of cluster.entries()) {
        const start = spots[i].clone()
        const startScale = item?.mesh.scale.clone()
        const startYaw = item?.mesh.rotation.y ?? 0
        const from = bristles.clone()
        yield beat('readyBroom', 0.46, (t) => {
          bristles.lerpVectors(from, start, t)
          bristles.addScaledVector(behindPaper, t)
          bristles.y = lerp(from.y, 0.002, t) + 0.082 * sin(PI * t)
          pose.twist = lerp(i ? 0.165 : 0, -0.105, t)
        })
        const brushEnd = pan.clone().add(offset(-0.107, -0.172))
        emitCue('broomSweep')
        yield beat('broomSweep', 0.74, (t) => {
          const travel = smoothstep(t, 0.055, 0.94)
          const at = start.clone().lerp(pan, travel)
          at.y = item?.flat
            ? lerp(start.y, 0.044, travel)
            : 0.039 + 0.008 * Math.abs(sin(PI * travel * 3)) + 0.014 * travel
          bristles.lerpVectors(start, brushEnd, Math.min(1, travel * 1.25))
          bristles.addScaledVector(behindPaper, 1 - travel)
          bristles.y = 0.002
          pose.twist = lerp(-0.105, 0.165, t)
          if (!item) return
          item.mesh.position.copy(at)
          if (item.flat) {
            item.mesh.rotation.y = startYaw + travel * 0.55
            const scale = 1 - 0.58 * smoothstep(travel, 0.55, 1)
            if (startScale) item.mesh.scale.copy(startScale).multiplyScalar(scale)
            item.shadow.rotation.set(-PI / 2, item.mesh.rotation.y, 0, 'YXZ')
          } else {
            item.mesh.rotation.x = travel * 6.3
          }
          item.shadow.position.set(at.x, 0.003, at.z)
        })
        item?.collect()
      }
      const glance = pending.length ? -0.29 : -1.22
      yield beat('inspect', seed ? 0.48 : 1.28, (t) => {
        pose.twist = 0.165 * (1 - t)
        pose.turn = glance * t
        pose.nod = 0.37 - 0.43 * t
      })
      yield beat('dustpanClose', 0.69, (t) => {
        planted = 1 - smoothstep(t, 0, 0.76)
        working = 1 - smoothstep(t, 0.22, 1)
        pose.bend = 0.183 * (1 - t)
      })
      emitCue('dustpanClose')
      yield beat('lifted', pending.length ? 0.42 : 1.36, (t) => {
        pose.turn = glance * (1 - t)
        pose.nod = -0.06 * (1 - t)
      })
    } while (pending.length)
    yield* walk(rig, 'exit', [stop, ...route.slice().reverse()])
  }
  return { perform, draw }
}
