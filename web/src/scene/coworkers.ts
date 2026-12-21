import * as T from 'three'
import { emitCue } from './cues'
import { box, curve, joint, material } from './model'
import { beat, behind, hallway, sideHall, turn, walk } from './visitorMotion'
import type { VisitorRig } from './visitorRig'
import type { createWater } from './water'

export function createCoolerWoman(rig: VisitorRig, water: ReturnType<typeof createWater>) {
  const { pose, world, grip, mouth, root } = rig
  const { tap, tube } = water
  const cup = new T.Vector3()
  let reach = 0
  let press = 0
  let fill = 0
  let flow = 0
  let carry = 0
  let sip = 0
  let held = false
  function draw() {
    const position = cup
      .clone()
      .lerp(world(-0.143, 1.113 + 0.016 * Math.abs(pose.swing), 0.523), carry)
    const tilt = 0.69 * sip
    const lip = mouth.localToWorld(new T.Vector3(0, -0.055, 0.049))
    position.lerp(lip, sip)
    water.draw(position, tilt, fill, flow, 0, held)
    const wrist = position.clone().add(new T.Vector3(-0.039, -0.012, 0.023))
    wrist.lerp(position.clone().addScaledVector(world(-1, 0, 0).sub(root.position), 0.047), carry)
    grip(-1, wrist, reach, 0, 1.45, root.rotation.y, 0.54)
    const button = tap.clone().add(new T.Vector3(-0.016, 0.274, 0.024))
    grip(1, button, press, 0.23, -0.1, 2.42, 0.25)
  }
  function moveCup(phase: string, duration: number, to: T.Vector3) {
    const start = cup.clone()
    return beat(phase, duration, (t) => cup.lerpVectors(start, to, t))
  }
  function* perform() {
    cup.copy(tube)
    fill = reach = press = flow = carry = sip = 0
    held = false
    yield* walk(rig, 'enter', [...behind, [0.565, -2.035]], { enter: true })
    yield turn(rig, 2.28)
    yield beat('reachDispenser', 1.12, (t) => {
      pose.crouch = t
      pose.bend = 0.74 * t
      pose.nod = 0.173 * t
      reach = t
    })
    emitCue('cupDispense')
    held = true
    yield moveCup('pullCup', 0.37, tube.clone().add(new T.Vector3(0, -0.116, 0.065)))
    yield moveCup('clearDispenser', 0.44, tube.clone().add(new T.Vector3(0, -0.045, 0.32)))
    const from = cup.clone()
    yield beat('underTap', 0.58, (t) => {
      cup.lerpVectors(from, tap, t)
      pose.bend = 0.74 - 0.355 * t
      press = t
    })
    emitCue('waterPour')
    for (let i = 0; i < 3; i++) {
      emitCue('coolerGlug')
      yield {
        phase: 'waterPour',
        duration: 0.59,
        run(p: number) {
          flow = fill = (i + p) / 3
        },
      }
    }
    flow = 0
    yield beat('withdrawCup', 0.42, (t) => {
      press = 1 - t
      cup.z = tap.z + 0.24 * t
    })
    yield beat('standWithCup', 1.1, (t) => {
      carry = t
      pose.crouch = 1 - t
      pose.bend = 0.385 * (1 - t)
      pose.nod = 0.173 * (1 - t)
      root.rotation.y = 2.28 - 1.84 * t
    })
    yield beat('raiseCup', 0.74, (t) => {
      sip = t
    })
    emitCue('waterSip')
    yield beat('sip', 0.72, (t) => {
      pose.nod = -0.157 * t
      fill = 1 - 0.22 * t
    })
    yield beat('lowerCup', 0.81, (t) => {
      pose.nod = -0.157 * (1 - t)
      sip = 1 - t
    })
    yield* walk(rig, 'walkAway', [[0.565, -2.035], ...behind.slice().reverse()])
  }
  return { perform, draw }
}

export function createSuitMan(rig: VisitorRig) {
  const leather = material(0x302a28, { roughness: 0.41 })
  const trim = material(0x19191b)
  const brass = material(0xb3a17b, { metalness: 0.6 })
  const bag = joint(rig.root, 'briefcase')
  box(bag, leather, [0, -0.208, 0], [0.114, 0.316, 0.442], 0.026)
  box(bag, trim, [0, -0.21, 0], [0.025, 0.32, 0.447], 0.011)
  box(bag, leather, [-0.055, -0.117, 0], [0.019, 0.137, 0.439], 0.009)
  for (const side of [-1, 1]) {
    box(bag, brass, [-0.063, -0.182, side * 0.136], [0.011, 0.049, 0.033], 0.004)
  }
  curve(
    bag,
    trim,
    [
      [0, -0.066, -0.077],
      [0, 0, -0.057],
      [0, 0, 0.057],
      [0, -0.066, 0.077],
    ],
    0.013,
  )
  function draw() {
    const { stride, swing } = rig.pose
    bag.position.set(-0.322, 0.825 + 0.023 * Math.abs(swing), 0.062 + 0.117 * stride)
    bag.rotation.x = -0.119 * stride
    rig.grip(-1, bag.getWorldPosition(new T.Vector3()), 1, 1.26, 1.48)
  }
  function* perform() {
    yield* walk(
      rig,
      'crossRoom',
      [
        ...hallway,
        [-2.04, -0.31],
        [-1.55, 0.97],
        [-0.92, 1.11],
        [0.43, 1.105],
        [1.79, 0.762],
        [4.36, 0.09],
        ...sideHall,
      ],
      { enter: true },
    )
  }
  return { perform, draw }
}
