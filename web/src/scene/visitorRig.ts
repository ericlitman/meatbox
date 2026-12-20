import * as T from 'three'
import { arm, face } from './character'
import { box, contact, curve, cylinder, joint, material, oval, sculpt } from './model'

export type VisitorKind = 'janitor' | 'coolerWoman' | 'suitMan' | 'deliveryGuy' | 'repairGuy'
const { sin } = Math
const { smoothstep } = T.MathUtils
const sole = material(0x191a1d)
const steel = material(0xa6a69b, { metalness: 0.52 })
const linen = material(0xe3e1d5)
const hair = material(0x392b26)
const skin = material(0xd2a48a)
const wardrobe = {
  repairGuy: [0x797453, 0x363732, 0.869, 0.113],
  janitor: [0x627582, 0x465661, 0.838, 0.16],
  coolerWoman: [0x949c89, 0x404047, 0.846, 0.089],
  suitMan: [0x283345, 0x242e3e, 0.916, 0.022],
  deliveryGuy: [0xada186, 0x494842, 0.852, 0.118],
}

function styleHead(head: T.Group, kind: VisitorKind) {
  const woman = kind === 'coolerWoman'
  const suit = kind === 'suitMan'
  const grey = material(0x656461)
  const locks = kind === 'janitor' ? grey : suit ? sole : hair
  head.scale.set(woman ? 0.94 : suit ? 0.96 : 1.05, suit ? 1.07 : 0.98, 1)
  oval(head, locks, [0, 0.064, -0.055], [0.149, 0.144, 0.13])
  for (const side of [-1, 1]) {
    oval(head, locks, [side * 0.13, 0.056, -0.016], [0.023, 0.076, 0.091])
    if (woman) {
      oval(head, steel, [side * 0.144, -0.059, 0.014], [0.014, 0.018, 0.014])
      curve(
        head,
        hair,
        [
          [side * 0.029, 0.17, 0.077],
          [side * 0.125, 0.101, 0.079],
          [side * 0.141, 0.014, 0.054],
          [side * 0.129, -0.055, 0.072],
        ],
        0.009,
      )
    }
    if (kind === 'janitor') {
      oval(head, grey, [side * 0.032, -0.095, 0.134], [0.041, 0.015, 0.014]).rotation.z =
        -side * 0.31
    }
  }
  if (woman || suit) {
    oval(head, locks, [0, 0.109, -0.016], [0.149, 0.104, 0.151])
    const fringe = oval(head, locks, [-0.031, 0.148, 0.051], [0.11, 0.054, 0.091])
    fringe.rotation.z = 0.37
    oval(head, locks, [0.103, 0.126, 0.031], [0.048, 0.053, 0.078])
    for (let i = 0; i < 5; i++) {
      const d = i * 0.012
      curve(
        head,
        material(woman ? 0x4d3930 : 0x29292b),
        [
          [0.06, 0.171 + d * 0.39, 0.078 - d],
          [-0.025, 0.16 + d, 0.135 - d],
          [-0.119, 0.105 + d, 0.081 - d],
          [-0.139, 0.052 + d, -0.065],
        ],
        0.005,
      )
    }
    if (woman) {
      oval(head, hair, [0, -0.01, -0.109], [0.137, 0.119, 0.099])
      oval(head, hair, [0, -0.071, -0.212], [0.096, 0.087, 0.079])
      oval(head, material(0x4f3831), [0, -0.063, -0.231], [0.087, 0.071, 0.065])
    }
    return
  }
  if (kind === 'repairGuy') {
    const wool = material(0x543d32)
    oval(head, wool, [0, 0.135, -0.015], [0.161, 0.117, 0.168])
    cylinder(head, wool, [0, 0.11, -0.014], 0.166, 0.064).scale.z = 1.03
    for (const side of [-1, 1]) {
      oval(head, grey, [side * 0.141, 0.035, 0.046], [0.014, 0.056, 0.035])
    }
    return
  }
  const cap = joint(head, 'cap', [0, 0.119, -0.012])
  cap.rotation.set(kind === 'janitor' ? 0.066 : -0.21, 0.05, -0.046)
  const twill = material(kind === 'janitor' ? 0x435663 : 0x795c47)
  oval(cap, twill, [0, 0.025, 0], [0.159, 0.112, 0.172])
  cylinder(cap, twill, [0, 0.019, 0], 0.158, 0.057, 0.162).scale.z = 1.06
  oval(cap, twill, [0, 0, 0.157], [0.15, 0.012, 0.119]).rotation.x = 0.11
  oval(cap, twill, [0, 0.135, 0], [0.016, 0.009, 0.016])
  box(cap, material(0xaaa997), [0, 0.044, 0.17], [0.071, 0.032, 0.008], 0.004)
}

function uniform(torso: T.Group, kind: VisitorKind, fabric: T.Material) {
  const suit = kind === 'suitMan'
  const woman = kind === 'coolerWoman'
  const waist = woman ? 0.147 : kind === 'janitor' ? 0.202 : 0.169
  const trim = material(suit ? 0x394353 : woman ? 0x7a8172 : 0x505957)
  sculpt(torso, fabric, [
    [suit || woman ? -0.076 : 0.023, suit || woman ? 0.192 : waist, 0.142],
    [0.064, woman ? 0.173 : waist + 0.003, 0.142, 0.009],
    [0.18, waist, 0.134, 0.019],
    [0.34, 0.179, 0.13, 0.037],
    [0.453, suit ? 0.225 : 0.201, 0.136, 0.062],
    [0.505, 0.182, 0.111, 0.071],
    [0.545, 0.097, 0.079, 0.082],
    [0.55, 0, 0, 0.082],
  ])
  const neck = joint(torso, 'neck', [0, 0.525, 0.089])
  cylinder(neck, skin, [0, 0.063, 0.021], 0.059, 0.16, 0.07).rotation.x = 0.29
  cylinder(neck, suit ? linen : fabric, [0, 0.016, 0.006], 0.085, 0.057, 0.095)
  if (suit || woman) {
    sculpt(torso, linen, [
      [0.241, 0, 0, 0.165],
      [0.432, 0.086, 0.024, 0.189],
      [0.525, 0.069, 0.02, 0.174],
    ])
  } else {
    cylinder(torso, sole, [0, 0.036, 0.005], waist + 0.016, 0.055).scale.z =
      0.158 / (waist + 0.016)
    box(torso, steel, [0, 0.034, 0.164], [0.067, 0.043, 0.008], 0.004)
    const pocket = joint(torso, 'pocket', [0.108, 0.368, 0.15])
    pocket.rotation.set(0.18, 0.42, 0)
    box(pocket, fabric, [0, 0, 0], [0.097, 0.109, 0.014], 0.007)
    box(pocket, kind === 'janitor' ? fabric : linen, [0, 0.039, 0.01], [0.096, 0.033, 0.008])
    box(pocket, trim, [0.02, 0.058, 0.012], [0.012, 0.045, 0.012])
  }
  for (const side of [-1, 1]) {
    const collar = box(
      neck,
      suit ? linen : fabric,
      [side * 0.057, -0.019, 0.088],
      [0.076, 0.087, 0.018],
      0.005,
    )
    collar.rotation.set(-0.24, side * 0.36, side * 0.51)
    if (suit || woman) {
      const width = suit ? 0.036 : 0.014
      sculpt(torso, trim, [
        [0.234, 0, 0, 0.162],
        [0.308, width * 0.6, 0.013, 0.17, side * 0.034],
        [0.418, width, 0.019, 0.182, side * 0.082],
        [0.463, width * 0.65, 0.016, 0.181, side * 0.103],
        [0.476, width, 0.017, 0.175, side * 0.092],
        [0.52, 0.011, 0.011, 0.163, side * 0.074],
        [0.524, 0, 0, 0.158, side * 0.07],
      ])
    }
  }
  for (let i = 0; i < (woman || suit ? 3 : 5); i++) {
    oval(torso, trim, [0, 0.088 + i * 0.078, 0.15 + i * 0.008], [0.009, 0.009, 0.005])
  }
  if (suit) {
    const tie = material(0x643436)
    box(neck, tie, [0, -0.025, 0.108], [0.047, 0.047, 0.027], 0.006).rotation.z = 0.76
    sculpt(torso, tie, [
      [0.258, 0, 0, 0.172],
      [0.299, 0.032, 0.013, 0.182],
      [0.463, 0.017, 0.014, 0.217],
      [0.493, 0.017, 0.01, 0.213],
    ])
  }
  if (kind === 'repairGuy') {
    const hide = material(0x583f28)
    for (const side of [-1, 1]) {
      const pouch = joint(torso, 'pouch', [side * 0.176, 0, 0.061])
      pouch.rotation.y = side * 1.04
      box(pouch, hide, [0, 0, 0], [0.13, 0.142, 0.068], 0.013)
      box(pouch, hide, [0, 0.037, 0.038], [0.131, 0.047, 0.015], 0.006)
      oval(pouch, steel, [0, 0.032, 0.047], [0.008, 0.008, 0.005])
      cylinder(pouch, steel, [0.035, 0.081, 0], 0.005, 0.066)
      cylinder(pouch, material(0xb55b29), [0.035, 0.143, 0], 0.014, 0.082)
    }
  }
  return neck
}

function leg(root: T.Group, side: number, pants: T.Material, kind: VisitorKind) {
  const slim = kind === 'coolerWoman'
  const width = slim ? 0.055 : 0.071
  const upper = cylinder(root, pants, [0, 0, 0], slim ? 0.076 : 0.088, 1, width)
  const lower = cylinder(root, pants, [0, 0, 0], width, 1, slim ? 0.041 : 0.059)
  const knee = oval(root, pants, [0, 0, 0], [width, width, width])
  const foot = joint(root, 'shoe')
  const leather = material(0x262427, { roughness: kind === 'suitMan' ? 0.26 : 0.6 })
  oval(foot, leather, [0, 0, 0.043], [0.067, slim ? 0.042 : 0.055, 0.148])
  box(foot, sole, [0, -0.035, 0.042], [0.119, 0.026, 0.266], 0.012)
  if (slim) foot.scale.set(0.84, 0.88, 0.9)
  else cylinder(foot, leather, [0, 0.04, 0], 0.063, 0.076)
  if (kind === 'repairGuy') {
    box(foot, sole, [0, -0.03, 0.041], [0.14, 0.034, 0.278], 0.012)
    cylinder(foot, leather, [0, 0.082, 0], 0.074, 0.091)
  }
  const shadow = contact(root, [0, 0.002, 0], 0.31, 0.49, 0.75)
  const up = new T.Vector3(0, 1, 0)
  function align(bone: T.Mesh, a: T.Vector3, b: T.Vector3) {
    const axis = a.clone().sub(b)
    bone.position.lerpVectors(a, b, 0.5)
    bone.scale.y = axis.length()
    bone.quaternion.setFromUnitVectors(up, axis.normalize())
  }
  function step(hip: T.Vector3, reach: number, lift: number, length: number, tread = 0) {
    const top = hip.clone()
    top.x += side * 0.089
    top.y -= 0.035
    foot.position.set(side * (slim ? 0.083 : 0.113), 0.05 + lift + tread, reach)
    foot.rotation.set(lift * 1.55, side * 0.09, 0)
    shadow.position.set(foot.position.x, 0.002, reach + 0.044)
    shadow.material.opacity = 0.76 * Math.exp(-19 * (lift + tread))
    const ankle = foot.position.clone()
    ankle.y += 0.043
    const axis = top.clone().sub(ankle)
    const bend = Math.sqrt(Math.max(0.001, length ** 2 - axis.lengthSq() / 4))
    const pole = new T.Vector3(side * 0.08, -axis.z, axis.y).normalize()
    knee.position.lerpVectors(top, ankle, 0.5).addScaledVector(pole, bend)
    align(upper, top, knee.position)
    align(lower, knee.position, ankle)
  }
  return { step, foot }
}

export function createVisitorRig(scene: T.Scene, kind: VisitorKind) {
  const [shirt, trousers, height, hunch] = wardrobe[kind]
  const fabric = material(shirt)
  const pants = material(trousers)
  const suit = kind === 'suitMan'
  const group = joint(scene, kind)
  const root = joint(group, 'walker')
  const pelvis = joint(root, 'pelvis')
  oval(pelvis, pants, [0, -0.027, 0], [0.179, 0.107, 0.132])
  const torso = joint(pelvis, 'torso')
  const neck = uniform(torso, kind, fabric)
  const { head, left, right, speak, mouth } = face(neck, (h) => styleHead(h, kind))
  speak(0)
  const limbs = [-1, 1].map((side) => {
    const sleeve = arm(
      torso,
      side,
      side > 0 ? 'left' : 'right',
      fabric,
      suit ? linen : fabric,
      kind !== 'deliveryGuy',
    )
    sleeve.shoulder.position.set(side * (suit ? 0.191 : 0.169), 0.454, 0.063)
    return { side, sleeve, ...leg(root, side, pants, kind) }
  })
  const pose = {
    elevation: 0,
    treads: [0, 0],
    footing: [0, 0],
    stride: 0,
    swing: 0,
    stepLength: 0,
    crouch: 0,
    bend: 0,
    turn: 0,
    nod: 0,
    twist: 0,
  }
  const world = (x: number, y: number, z: number) => root.localToWorld(new T.Vector3(x, y, z))

  function grip(
    side: number,
    target: T.Vector3,
    weight = 1,
    pitch = 0,
    roll = -side * 1.45,
    yaw = root.rotation.y,
    curl = 0.84,
  ) {
    const { sleeve } = limbs[side > 0 ? 1 : 0]
    const swing = -side * pose.stride
    const rest = world(
      side * 0.267,
      pelvis.position.y - 0.082 + 0.041 * Math.abs(swing),
      0.094 + 0.202 * swing,
    )
    const angle = new T.Quaternion().setFromEuler(
      new T.Euler(1.39, root.rotation.y, -side * 1.32, 'YXZ'),
    )
    angle.slerp(new T.Quaternion().setFromEuler(new T.Euler(pitch, yaw, roll, 'YXZ')), weight)
    const wrist = rest
      .lerp(target, weight)
      .sub(new T.Vector3(0, -0.009, 0.046).applyQuaternion(angle))
    const origin = sleeve.shoulder.getWorldPosition(new T.Vector3())
    const axis = wrist.clone().sub(origin)
    const bend = Math.sqrt(Math.max(0.002, 0.302 ** 2 - axis.lengthSq() / 4))
    axis.normalize()
    const pole = new T.Vector3(side * 0.69, -1, -0.53).applyQuaternion(root.quaternion)
    pole.addScaledVector(axis, -pole.dot(axis)).normalize()
    const elbow = origin.lerp(wrist, 0.5).addScaledVector(pole, bend)
    sleeve.reach([...wrist.toArray(), 0, 0.25 + (curl - 0.25) * weight], 0, angle, elbow)
  }

  const feet = limbs.map(({ foot }) => foot)
  function placeFeet() {
    const { stride, swing, crouch } = pose
    const lift = Math.abs(swing)
    const hipHeight = height + pose.elevation - 0.262 * crouch + 0.026 * lift
    pelvis.position.set(0.021 * swing, hipHeight, -0.123 * crouch)
    for (const { side, step } of limbs) {
      const leg = side > 0 ? 1 : 0
      step(
        pelvis.position,
        side * stride * pose.stepLength + pose.footing[leg],
        Math.max(0, side * swing) * (kind === 'janitor' ? 0.044 : 0.077),
        (height - 0.096) / 2,
        pose.treads[leg],
      )
    }
    return feet
  }

  function draw(time: number) {
    const { stride, swing, bend, turn, nod, twist } = pose
    const breath = sin(time * 1.88)
    torso.rotation.set(
      hunch + bend + 0.009 * breath,
      twist + stride * 0.057,
      (suit ? 0.012 : 0.036) * swing,
      'YXZ',
    )
    head.rotation.set(
      0.127 + nod + 0.018 * breath,
      turn - 0.064 * stride,
      suit ? -0.012 : -0.057,
      'YXZ',
    )
    for (const eye of [left, right]) {
      const age = (time + (eye === left ? 0.02 : 0)) % 3.79
      const blink = smoothstep(age, 0, 0.097) - smoothstep(age, 0.15, 0.33)
      eye.lid.rotation.x = (kind === 'repairGuy' ? 0.35 : 0.16) + blink * 1.32
      eye.pupil.scale.z = 1 - blink * 0.4
      eye.pupil.position.x = turn * 0.011
    }
    placeFeet()
    for (const { side } of limbs) {
      grip(side, new T.Vector3(), 0)
    }
  }
  return { kind, group, root, world, pose, draw, grip, mouth, placeFeet }
}
export type VisitorRig = ReturnType<typeof createVisitorRig>
