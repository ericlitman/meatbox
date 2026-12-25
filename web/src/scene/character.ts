import * as T from 'three'
import {
  box,
  contact,
  curve,
  cylinder,
  joint,
  material,
  mesh,
  oval,
  sculpt,
  type Point,
} from './model'
import { desktop } from './desk'

const skin = material(0xd2a48a)
const cheek = material(0xad7967)
const hair = material(0x2b2422)
const shirt = material(0xd5d5c8)
const seams = material(0xabaea6)
const trousers = material(0x2c3034)
const charcoal = material(0x1c1d21)

function chair(scene: T.Scene) {
  const base = joint(scene, 'base', [0, 0, -0.63])
  const swivel = joint(base, 'swivel', [0, 0.438, 0])
  const fabric = material(0x737c7f)
  cylinder(base, charcoal, [0, 0.26, 0], 0.041, 0.365)
  for (let i = 0; i < 5; i++) {
    const leg = joint(base, 'spoke')
    leg.rotation.y = (2 * Math.PI * i) / 5
    box(leg, trousers, [0, 0.091, 0.136], [0.043, 0.032, 0.294], 0.01).rotation.x = 0.13
    cylinder(leg, charcoal, [0, 0.037, 0.274], 0.037, 0.048).rotation.z = Math.PI / 2
    contact(leg, [0, 0.002, 0.274], 0.17, 0.17, 0.7)
  }
  box(swivel, fabric, [0, 0, 0], [0.52, 0.09, 0.474], 0.044)
  box(swivel, trousers, [0, 0.166, -0.24], [0.085, 0.42, 0.045], 0.015)
  box(swivel, fabric, [0, 0.39, -0.234], [0.507, 0.413, 0.118], 0.059).rotation.x = -0.1
  return { base, swivel }
}

function hairstyle(head: T.Group) {
  oval(head, hair, [0, 0.086, -0.035], [0.151, 0.13, 0.143])
  const brown = material(0x392f2b, { roughness: 0.55 })
  const highlight = material(0x453932)
  function lock(points: Point[], radius: number, surface: T.Material) {
    const strand = curve(head, surface, points, radius)
    const { path, tubularSegments, radialSegments } = strand.geometry.parameters
    const vertices = strand.geometry.attributes.position
    const point = new T.Vector3()
    for (let i = 0; i < vertices.count; i++) {
      const t = Math.floor(i / (radialSegments + 1)) / tubularSegments
      const taper = Math.pow(Math.sin(Math.PI * t), 0.6)
      point.fromBufferAttribute(vertices, i).lerp(path.getPointAt(t), 1 - taper)
      vertices.setXYZ(i, point.x, point.y, point.z)
    }
    strand.geometry.computeVertexNormals()
  }
  for (const side of [-1, 1]) {
    oval(head, hair, [side * 0.126, 0.055, -0.023], [0.028, 0.09, 0.096])
    for (let i = 0; i < 7; i++) {
      const z = 0.107 - i * 0.021
      const y = 0.144 + Math.sin(i * 0.37) * 0.047
      const reach = side < 0 ? -0.084 : 0.109
      const crest = y + (side < 0 ? 0.018 : 0.006)
      const edge = 0.05 + i * 0.014
      const tip = side * (0.139 + 0.017 * Math.sin(i * 1.7))
      lock(
        [
          [0.051, y - 0.027, z],
          [0.043 + 0.044 * side, crest, z + 0.006],
          [reach, y - 0.003, z],
          [side * 0.135, edge + 0.035, z - 0.034],
          [tip, edge, z - 0.052],
        ],
        0.032,
        i % 2 ? hair : brown,
      )
      lock(
        [
          [0.052, y - 0.021, z + 0.008],
          [0.043 + 0.044 * side, crest + 0.022, z + 0.027],
          [reach, y + 0.019, z + 0.025],
          [side * 0.145, edge + 0.018, z - 0.022],
        ],
        0.005,
        i % 2 ? brown : highlight,
      )
    }
  }
  lock(
    [
      [0.048, 0.154, 0.11],
      [-0.022, 0.138, 0.151],
      [-0.09, 0.097, 0.143],
      [-0.113, 0.055, 0.113],
    ],
    0.012,
    hair,
  )
  lock(
    [
      [0.056, 0.169, 0.038],
      [0.026, 0.213, 0.041],
      [-0.017, 0.245, 0.01],
    ],
    0.006,
    hair,
  )
  lock(
    [
      [0.041, 0.175, 0.02],
      [0.101, 0.209, 0.023],
      [0.148, 0.212, 0.008],
    ],
    0.007,
    hair,
  )
  lock(
    [
      [-0.03, 0.194, 0.021],
      [-0.091, 0.223, 0.024],
      [-0.15, 0.209, 0.008],
    ],
    0.006,
    hair,
  )
}

function eye(head: T.Group, side: number, name: string) {
  const socket = joint(head, 'socket', [side * 0.055, 0.017, 0.117])
  socket.rotation.y = side * 0.32
  oval(socket, material(0x936e63), [0, -0.013, -0.006], [0.054, 0.051, 0.018])
  oval(socket, material(0x654941), [0, 0, 0.001], [0.052, 0.036, 0.016])
  curve(
    socket,
    cheek,
    [
      [-0.042, -0.023, 0.007],
      [0, -0.044, 0.011],
      [0.041, -0.024, 0.006],
    ],
    0.004,
  )
  const eye = joint(socket, name + 'Eye', [0, 0, 0.008])
  const white = oval(eye, material(0xe2dbcd), [0, 0, 0], [0.039, 0.029, 0.022])
  const pupil = joint(eye, 'pupil')
  oval(pupil, hair, [-side * 0.004, -0.007, 0.02], [0.015, 0.016, 0.006])
  oval(pupil, charcoal, [-side * 0.004, -0.007, 0.024], [0.009, 0.01, 0.004])
  const glint = oval(pupil, shirt, [-side * 0.004 - 0.004, -0.003, 0.028], [0.003, 0.003, 0.002])
  const lid = joint(socket, name + 'Eyelid', [0, 0, 0.008])
  mesh(
    lid,
    new T.SphereGeometry(1, 32, 16, 0, 2 * Math.PI, 0, Math.PI / 2),
    material(0xaf816e),
    [0, 0, 0],
  ).scale.set(0.044, 0.033, 0.026)
  curve(
    lid,
    hair,
    [
      [-0.043, 0, 0],
      [-0.032, 0, 0.018],
      [0, 0, 0.027],
      [0.032, 0, 0.018],
      [0.043, 0, 0],
    ],
    0.003,
  )
  const brow = curve(
    socket,
    hair,
    [
      [-side * 0.044, 0.052, 0.014],
      [0, 0.042, 0.023],
      [side * 0.047, 0.035, 0.008],
    ],
    0.009,
  )
  return { eye, lid, pupil, brow, white, glint }
}

export function face(neck: T.Group, style = hairstyle) {
  const head = joint(neck, 'head', [0, 0.196, 0.059])
  head.rotation.set(0.19, -0.084, -0.047)
  sculpt(head, skin, [
    [-0.182, 0, 0, 0.071],
    [-0.175, 0.054, 0.057, 0.067],
    [-0.141, 0.081, 0.09, 0.045],
    [-0.086, 0.102, 0.11, 0.021],
    [-0.046, 0.124, 0.123, 0.009],
    [0.024, 0.134, 0.136, -0.004],
    [0.089, 0.14, 0.138, -0.011],
    [0.15, 0.122, 0.115, -0.015],
    [0.189, 0.064, 0.07],
    [0.194, 0, 0],
  ])
  for (const side of [-1, 1]) {
    oval(head, skin, [side * 0.132, -0.015, 0.004], [0.033, 0.052, 0.023])
    oval(head, cheek, [side * 0.14, -0.014, 0.02], [0.018, 0.032, 0.009])
  }
  const left = eye(head, 1, 'left')
  const right = eye(head, -1, 'right')
  sculpt(head, skin, [
    [-0.079, 0, 0, 0.147],
    [-0.07, 0.024, 0.032, 0.147],
    [-0.055, 0.025, 0.037, 0.146],
    [0.019, 0.014, 0.014, 0.13],
    [0.04, 0, 0, 0.126],
  ])
  const lip = oval(head, cheek, [0, -0.135, 0.133], [0.026, 0.005, 0.003])
  const mouth = joint(head, 'mouth', [0, -0.113, 0.137])
  curve(
    mouth,
    material(0x523429),
    [
      [-0.044, -0.008, -0.01],
      [-0.02, 0.002, 0],
      [0.012, 0.003, 0],
      [0.043, -0.004, -0.011],
    ],
    0.004,
  )
  const opening = oval(mouth, material(0x31191b), [0, 0, 0], [0.04, 0.019, 0.006])
  const tongue = oval(mouth, material(0x9a5248), [0, 0, 0], [0.024, 0.005, 0.002])
  function speak(level: number) {
    mouth.scale.set(1 - level * 0.12, 1, 1)
    mouth.position.y = -0.113 + 0.006 * level
    opening.visible = tongue.visible = level > 0
    opening.scale.y = 0.003 + 0.018 * level
    opening.position.y = -level * 0.015
    tongue.scale.y = 0.005 * level
    tongue.position.set(0, -level * 0.026, 0.005)
    lip.position.y = -0.13 - level * 0.017
  }
  style(head)
  return {
    head,
    mouth,
    speak,
    left,
    right,
    leftEye: left.eye,
    leftEyelid: left.lid,
    rightEye: right.eye,
    rightEyelid: right.lid,
  }
}

function limb(parent: T.Group, surface: T.Material, end: Point, near: number, far: number) {
  const vector = new T.Vector3(...end)
  const part = cylinder(parent, surface, [0, 0, 0], far, vector.length(), near)
  part.position.copy(vector).multiplyScalar(0.5)
  part.quaternion.setFromUnitVectors(new T.Vector3(0, 1, 0), vector.normalize())
}

function leg(pelvis: T.Group, side: number, name: string) {
  const hip = joint(pelvis, name + 'Hip', [side * 0.1, 0.002, 0])
  const knee = joint(hip, name + 'Knee', [side * 0.04, -0.033, 0.406])
  limb(hip, trousers, knee.position.toArray(), 0.098, 0.072)
  oval(knee, trousers, [0, 0, 0], [0.073, 0.075, 0.071])
  limb(knee, trousers, [side * 0.027, -0.403, -side * 0.07], 0.072, 0.053)
  const foot = joint(knee, 'shoe', [side * 0.027, -0.441, 0.039 - side * 0.07])
  foot.rotation.y = side * 0.12
  oval(foot, charcoal, [0, 0, 0.02], [0.064, 0.055, 0.143])
  box(foot, charcoal, [0, -0.034, 0.02], [0.115, 0.027, 0.258], 0.013)
  return { hip, knee, foot }
}

export function arm(
  torso: T.Group,
  side: number,
  name: string,
  fabric = shirt,
  cuff = seams,
  long = false,
) {
  const shoulder = joint(torso, name + 'Shoulder', [side * 0.168, 0.493, 0.129])
  const upper = joint(shoulder, 'upperArm')
  const elbow = joint(shoulder, name + 'Elbow')
  const forearm = joint(elbow, 'forearm')
  const hand = joint(elbow, name + 'Hand')
  oval(shoulder, fabric, [0, 0, 0], [0.077, 0.079, 0.09])
  if (long) {
    limb(upper, fabric, [0, 1, 0], 0.077, 0.059)
    oval(elbow, fabric, [0, 0, 0], [0.061, 0.061, 0.061])
    limb(forearm, fabric, [0, 0.94, 0], 0.059, 0.041)
    limb(forearm, cuff, [0, 1, 0], 0.054, 0.038)
  } else {
    limb(upper, skin, [0, 1, 0], 0.054, 0.041)
    limb(upper, fabric, [0, 0.71, 0], 0.078, 0.063)
    limb(upper, cuff, [0, 0.75, 0], 0.074, 0.062)
    oval(elbow, skin, [0, 0, 0], [0.042, 0.04, 0.042])
    limb(forearm, skin, [0, 1, 0], 0.04, 0.024)
  }
  oval(hand, skin, [0, 0, 0], [0.032, 0.024, 0.031])
  oval(hand, skin, [0, 0.001, 0.027], [0.049, 0.022, 0.043])
  const fingers: { finger: T.Group; tip: T.Group }[] = []
  for (let i = 0; i < 4; i++) {
    const x = (i - 1.5) * 0.022
    const finger = joint(hand, 'finger', [x, 0.001, 0.049])
    const tip = joint(finger, 'tip', [0, -0.002, 0.029])
    const end: Point = [x * 0.12, -0.014, 0.04 - Math.abs(i - 1) * 0.006]
    limb(finger, skin, tip.position.toArray(), 0.011, 0.01)
    oval(tip, skin, [0, 0, 0], [0.01, 0.01, 0.01])
    limb(tip, skin, end, 0.01, 0.009)
    oval(tip, skin, end, [0.009, 0.009, 0.009])
    fingers.push({ finger, tip })
  }
  const thumb = joint(hand, 'thumb', [-side * 0.03, 0, 0])
  curve(
    thumb,
    skin,
    [
      [0, 0, 0],
      [-side * 0.024, -0.01, 0.023],
      [-side * 0.032, -0.011, 0.055],
    ],
    0.013,
  )

  oval(thumb, skin, [-side * 0.032, -0.011, 0.055], [0.013, 0.013, 0.013])
  const up = new T.Vector3(0, 1, 0)
  function aim(segment: T.Group, vector: T.Vector3) {
    segment.scale.y = vector.length()
    segment.quaternion.setFromUnitVectors(up, vector.normalize())
  }
  function reach(
    [x, y, z, yaw, curl]: HandPose,
    tap = 0,
    orientation?: T.Quaternion,
    elbowTarget?: T.Vector3,
    weight = 1,
  ) {
    const origin = shoulder.getWorldPosition(new T.Vector3())
    const target = new T.Vector3(x, y, z)
    const axis = target.clone().sub(origin)
    const bend = Math.sqrt(Math.max(0.0025, 0.296 ** 2 - axis.lengthSq() / 4))
    axis.normalize()
    const pole = new T.Vector3(side * 0.86, -1, 0.15)
    pole.addScaledVector(axis, -pole.dot(axis)).normalize()
    const hinge = origin.clone().lerp(target, 0.5).addScaledVector(pole, bend)
    const clearance = T.MathUtils.smoothstep(Math.max(z, hinge.z), -0.56, -0.425)
    hinge.y = Math.max(hinge.y, 0.817 + clearance * (desktop + 0.056 - 0.817))
    const grip = T.MathUtils.smoothstep(curl, 0.7, 1)
    hinge.y += grip * Math.max(0, y - 0.137 - hinge.y)
    hinge.z -= grip * 0.095 * T.MathUtils.smoothstep(y, 1.024, 1.115)
    if (elbowTarget) hinge.lerp(elbowTarget, weight)
    const inverse = shoulder.getWorldQuaternion(new T.Quaternion()).invert()
    elbow.position.copy(hinge).sub(origin).applyQuaternion(inverse)
    hand.position.copy(target).sub(hinge).applyQuaternion(inverse)
    hand.quaternion.setFromAxisAngle(up, yaw)
    if (orientation) hand.quaternion.slerp(orientation, weight)
    hand.quaternion.premultiply(inverse)
    aim(upper, elbow.position.clone())
    aim(forearm, hand.position.clone())
    fingers.forEach(({ finger, tip }, i) => {
      finger.rotation.x = curl * 0.47 - (i === 0 ? tap : 0)
      tip.rotation.x = curl * 1.06
    })
    thumb.rotation.x = curl * 0.51
  }
  function point(amount: number) {
    const { finger, tip } = fingers[3]
    finger.rotation.x *= 1 - amount
    tip.rotation.x *= 1 - amount
  }
  return { shoulder, elbow, hand, reach, point }
}

export type HandPose = [x: number, y: number, z: number, yaw: number, curl: number]

export function createCharacter(scene: T.Scene) {
  const root = joint(scene, 'root', [0, 0, -0.593])
  const pelvis = joint(root, 'pelvis', [0, 0.52, 0])
  oval(pelvis, trousers, [0, 0, 0], [0.19, 0.105, 0.138])
  const torso = joint(pelvis, 'torso')
  sculpt(torso, shirt, [
    [0, 0.165, 0.127],
    [0.084, 0.176, 0.134, 0.007],
    [0.151, 0.155, 0.102, 0.028],
    [0.19, 0.171, 0.117, 0.035],
    [0.215, 0.153, 0.113, 0.049],
    [0.321, 0.168, 0.118, 0.073],
    [0.448, 0.205, 0.134, 0.109],
    [0.51, 0.21, 0.118, 0.126],
    [0.549, 0.145, 0.107, 0.14],
    [0.56, 0.067, 0.068, 0.161],
  ])
  const neck = joint(torso, 'neck', [0, 0.53, 0.167])
  limb(neck, skin, [0, 0.137, 0.041], 0.066, 0.057)
  cylinder(neck, shirt, [0, 0.031, 0], 0.093, 0.057, 0.104).rotation.x = 0.32
  for (const side of [-1, 1]) {
    const collar = box(neck, shirt, [side * 0.055, 0.003, 0.079], [0.075, 0.079, 0.018], 0.006)
    collar.rotation.set(0.28, side * 0.46, side * 0.57)
  }
  box(neck, trousers, [0, -0.022, 0.091], [0.047, 0.047, 0.03], 0.007).rotation.z = 0.69
  const tie = sculpt(torso, trousers, [
    [0.301, 0, 0, 0.21],
    [0.332, 0.035, 0.009, 0.223],
    [0.402, 0.024, 0.009, 0.244],
    [0.498, 0.016, 0.009, 0.258],
  ])
  box(torso, shirt, [0.107, 0.389, 0.202], [0.092, 0.09, 0.012], 0.006).rotation.set(0.24, 0.41, 0)
  curve(
    torso,
    seams,
    [
      [0.065, 0.432, 0.226],
      [0.102, 0.435, 0.211],
      [0.147, 0.431, 0.19],
    ],
    0.003,
  )
  for (const side of [-1, 1]) {
    curve(
      torso,
      shirt,
      [
        [side * 0.164, 0.349, 0.085],
        [side * 0.118, 0.313, 0.151],
        [side * 0.077, 0.31, 0.161],
      ],
      0.006,
    )
    curve(
      torso,
      shirt,
      [
        [side * 0.151, 0.297, 0.084],
        [side * 0.111, 0.284, 0.149],
        [side * 0.068, 0.257, 0.149],
      ],
      0.005,
    )
  }
  const left = arm(torso, 1, 'left')
  const right = arm(torso, -1, 'right')
  const leftLeg = leg(pelvis, 1, 'left')
  const rightLeg = leg(pelvis, -1, 'right')
  const features = face(neck)
  const bridge = joint(features.head, 'eyeBridge', [0, 0.017, 0.12])
  return {
    root,
    pelvis,
    torso,
    neck,
    ...features,
    bridge,
    ...chair(scene),
    reachLeft: left.reach,
    reachRight: right.reach,
    point: right.point,
    leftShoulder: left.shoulder,
    leftElbow: left.elbow,
    leftHand: left.hand,
    rightShoulder: right.shoulder,
    rightElbow: right.elbow,
    rightHand: right.hand,
    leftHip: leftLeg.hip,
    leftKnee: leftLeg.knee,
    rightHip: rightLeg.hip,
    rightKnee: rightLeg.knee,
    leftLeg,
    rightLeg,
    tie,
  }
}
