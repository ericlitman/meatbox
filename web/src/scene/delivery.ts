import * as T from 'three'
import { emitCue } from './cues'
import type { createDesk } from './desk'
import { createCart, ream, thickness } from './mailCart'
import { beat, sideHall, turn, walk, type Stop } from './visitorMotion'
import type { VisitorRig } from './visitorRig'

const { PI, sin, cos } = Math
const { smoothstep } = T.MathUtils
const world = (obj: T.Object3D) => obj.getWorldPosition(new T.Vector3())

export function createDelivery(rig: VisitorRig, desk: ReturnType<typeof createDesk>) {
  const { group, root, pose, grip } = rig
  const { cart, handle, wheels, fresh, approved, stampCart } = createCart(group)
  const { stack: blank } = ream(fresh, false)
  const { stack: stamped, stamp } = ream(desk.output.stack, true)
  let pushing = 1
  let pulling = 0
  let holding = 0
  let bay = desk.feeder
  let load = blank
  let rolled = 0

  function draw() {
    for (const side of [-1, 1]) {
      if (pushing) {
        const bar = handle.localToWorld(new T.Vector3(side * 0.176, 0, 0))
        grip(side, bar, pushing, 0.64, 0, root.rotation.y, 1)
      }
      if (pulling && side === 1) grip(side, world(bay.handle), pulling, 0.44, 0, 0)
      if (holding) {
        const palm = load.localToWorld(new T.Vector3(side * 0.166, thickness * 0.42, 0))
        grip(side, palm, holding, 0, -side * 1.42, load.rotation.y, 0.34)
      }
    }
  }

  function* push(phase: string, stops: Stop[], enter = false) {
    const start = rolled
    yield* walk(rig, phase, stops, {
      enter,
      push(distance) {
        cart.position.copy(rig.world(0, 0, 0.974))
        cart.rotation.y = root.rotation.y
        rolled = start + distance
        for (const wheel of wheels) wheel.rotation.x = rolled / 0.067
      },
    })
  }

  function* slide(open: boolean) {
    yield beat('reachBay', 0.52, (t) => {
      pulling = t
      pose.bend = (open ? 0.547 : 0.278) * t
      pose.crouch = 0.89 * t
      pose.nod = 0.23 * t
    })
    emitCue(open ? 'deskBayOpen' : 'deskBayClose')
    yield beat(open ? 'openBay' : 'closeBay', 0.64, (t) => {
      const extension = open ? t : 1 - t
      bay.slide(extension)
      pose.bend = 0.547 - 0.269 * extension
    })
    const bend = pose.bend
    yield beat('releaseBay', 0.39, (t) => {
      pulling = 1 - t
      pose.bend = bend * (1 - t)
      pose.crouch = 0.89 * (1 - t)
      pose.nod = 0.23 * (1 - t)
    })
  }

  function* transfer(side: number) {
    const refill = side > 0
    const rack = refill ? fresh : approved
    const tray = world(bay.stack)
    const basket = world(rack)
    const yaw = Math.atan2(basket.x - root.position.x, basket.z - root.position.z)
    if (refill) yield turn(rig, yaw, 0.84)
    group.attach(load)
    load.rotation.set(0, refill ? PI : 0, 0)
    yield beat(refill ? 'gripReam' : 'gripApproved', 0.79, (t) => {
      holding = t
      pose.bend = (refill ? 0.245 : 0.532) * t
      pose.crouch = (refill ? 0.285 : 1) * t
      pose.nod = 0.165 * t
    })
    function carry(t: number) {
      const rotation = smoothstep(t, 0.17, 0.85)
      const angle = yaw * rotation
      const a = smoothstep(t, 0, 0.28)
      const b = smoothstep(t, 0.75, 1)
      pose.crouch = 1 - a + b * 0.285
      pose.bend = 0.532 - 0.44 * a + 0.153 * b
      root.rotation.y = angle
      load.rotation.y = side * PI * rotation
      const lifted = new T.Vector3(
        root.position.x + 0.449 * sin(angle),
        1.076 + 0.048 * sin(PI * t),
        root.position.z + 0.449 * cos(angle),
      )
      load.position.copy(tray).lerp(lifted, a).lerp(basket, b)
      load.rotation.x = 0.103 * sin(PI * rotation)
    }
    yield beat(refill ? 'loadFresh' : 'carryApproved', 2.36, (t) => carry(refill ? 1 - t : t))
    emitCue(refill ? 'paperReamLoad' : 'paperStackDrop')
    yield beat('releaseStack', 0.53, (t) => {
      holding = 1 - t
      pose.bend = (refill ? 0.532 : 0.245) * (1 - t)
      pose.crouch = (refill ? 1 : 0.285) * (1 - t)
      pose.nod = 0.165 * (1 - t)
    })
    if (refill) bay.stack.attach(load)
    else {
      rack.attach(load)
      yield turn(rig, 0, 0.84)
    }
  }

  function* service(side: number) {
    const refill = side > 0
    bay = refill ? desk.feeder : desk.output
    load = refill ? blank : stamped
    yield beat('park', 0.32, (t) => {
      pushing = 1 - t
    })
    const { x, z } = root.position
    const path: Stop[] = [
      [x, z],
      [x, -1.245],
      [side * 0.788, -1.089],
    ]
    if (refill) path.splice(2, 0, [1.685, -1.127])
    yield* walk(rig, refill ? 'toFeeder' : 'toOutput', path, { speed: 0.92 })
    yield turn(rig, 0)
    yield* slide(true)
    yield* transfer(side)
    yield* slide(false)
    yield* walk(rig, 'returnToCart', path.reverse(), { speed: 0.92 })
    yield turn(rig, -PI / 2)
    yield beat('gripBar', 0.35, (t) => {
      pushing = t
    })
  }

  function* perform() {
    stampCart()
    stamp()
    fresh.add(blank)
    desk.output.stack.add(stamped)
    for (const stack of [blank, stamped]) {
      stack.position.set(0, 0, 0)
      stack.rotation.set(0, 0, 0)
    }
    blank.rotation.y = PI
    yield* push(
      'enter',
      [
        ...sideHall.slice().reverse(),
        [4.99, -0.72],
        [3.52, -1.61],
        [2.324, -1.68],
      ],
      true,
    )
    yield* service(1)
    yield* push('crossBehindDesk', [
      [2.324, -1.68],
      [-0.476, -1.68],
    ])
    yield* service(-1)
    yield* push('exit', [
      [-0.476, -1.68],
      [-2.25, -1.68],
      [-3.41, -2.36],
      [-4, -3.83],
      [-4.3, -6.8],
    ])
  }
  return { perform, draw }
}
