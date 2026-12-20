import * as T from 'three'
import type { createCharacter, HandPose } from './character'
import { emitCue } from './cues'
import { contact, type Point } from './model'
import type { createPaperFeed } from './paper'
import type { createProps } from './props'
import { restLeft, restRight, type createRitual, type Step } from './ritual'
import { createWater } from './water'

const { lerp, smoothstep } = T.MathUtils
const { sin, cos, PI } = Math
const coolerPath = new T.CatmullRomCurve3([
  new T.Vector3(0, 0, -0.892),
  new T.Vector3(0.56, 0, -0.911),
  new T.Vector3(0.93, 0, -1.17),
  new T.Vector3(0.88, 0, -1.586),
  new T.Vector3(0.48, 0, -2.075),
])

export function createCoolerTrip(
  scene: T.Scene,
  worker: ReturnType<typeof createCharacter>,
  props: ReturnType<typeof createProps>,
  papers: ReturnType<typeof createPaperFeed>,
  ritual: ReturnType<typeof createRitual>,
) {
  const frame = props.frame.position
  const posterPath = new T.CatmullRomCurve3([
    coolerPath.getPointAt(0),
    new T.Vector3(-0.46, 0, -0.973),
    new T.Vector3(-0.996, 0, -1.397),
    new T.Vector3(-1.817, 0, -1.895),
    new T.Vector3(frame.x - 0.235, 0, frame.z + 0.717),
  ])
  let path = coolerPath
  const { root, base, torso, head, leftLeg, rightLeg } = worker
  const { pose, move } = ritual
  const soles = [leftLeg, rightLeg].map((leg) => ({
    leg,
    shadow: contact(scene, [0, 0.002, 0], 0.28, 0.444, 0),
  }))
  const water = createWater(scene, props)
  const { x, z } = props.unit.position
  const tube = water.tube.toArray()
  const tap = water.tap.toArray()
  const out: Point = [x + 0.097, 0.562, z + 0.449]
  const chest: Point = [0.941, 1.114, -1.829]
  let held = false
  let away = false
  let flowing = 0
  let location: Point = tube
  const body = {
    roll: 0,
    stand: 0,
    walk: 0,
    yaw: 0,
    stride: 0,
    swing: 0,
    crouch: 0,
    bend: 0,
    turn: 0,
    reach: 0,
    press: 0,
    fill: 0,
    sip: 0,
    crush: 0,
    anger: 0,
    lift: 0,
    gaze: 0,
    tremble: 0,
    point: 0,
    nod: 0,
  }

  function beat(
    phase: string,
    duration: number,
    target: Partial<typeof body>,
    to = location,
  ): Step {
    const from = location
    const initial = { ...body }
    const keys = Object.keys(target) as (keyof typeof body)[]
    return move(phase, duration, {}, 0, (t) => {
      for (const key of keys) body[key] = lerp(initial[key], target[key]!, t)
      location = [lerp(from[0], to[0], t), lerp(from[1], to[1], t), lerp(from[2], to[2], t)]
    })
  }

  function* walk(back: boolean, angry = false) {
    const poster = path === posterPath
    const steps = poster ? 8 : 6
    const speed = angry ? 0.348 : back ? 0.54 : 0.439
    const start = back ? 1 : 0
    const heading = (t: number) => {
      const tangent = path.getTangentAt(t)
      const angle = Math.atan2(tangent.x, tangent.z)
      if (poster) return angle + (back ? PI : 0)
      return (angle < 0 ? angle + 2 * PI : angle) - (back ? PI : 0)
    }
    yield beat('pivot', 0.55, { yaw: heading(start), bend: angry ? 0.223 : 0.087 })
    for (let i = 0; i < steps; i++) {
      const phaseName = back ? 'walkBack' : poster ? 'walkToPoster' : 'walkToCooler'
      yield move(phaseName, speed, {}, 0, (_, p) => {
        const fraction = (p + i) / steps
        body.walk = back ? 1 - fraction : fraction
        body.yaw = heading(body.walk)
        const phase = PI * (i + p)
        const envelope = Math.min(1, i + p, steps - i - p)
        body.stride = cos(phase) * envelope
        body.swing = sin(phase)
      })
      emitCue('footstep')
    }
    yield beat('turn', 0.63, {
      yaw: back ? 0 : poster ? -3.42 : 2.115,
      stride: 0,
      swing: 0,
      bend: 0.071,
    })
  }

  function* drink() {
    yield beat('raiseCup', 0.64, { sip: 0.82, bend: 0.113 })
    emitCue('waterSip')
    yield beat('sip', 0.79, { sip: 1, fill: 0, bend: 0.034 })
    yield beat('lowerCup', 0.7, { sip: 0 })
    emitCue('posterGlance')
    yield beat('lookAtPoster', 0.88, { yaw: 3.14, turn: 0.51, gaze: 1 }, [0.654, 0.99, -2.43])
    yield beat('posterGlance', 1.44, {})
    yield beat('lookDown', 0.84, { yaw: 1.39, turn: 0, gaze: 0 }, chest)
  }

  function* depart(route: T.CatmullRomCurve3) {
    path = route
    away = true
    location = tube
    emitCue('chairRoll')
    yield move(
      'rollBack',
      0.86,
      {
        right: [-0.29, 0.776, -0.813, 0.34, 0.28],
        left: [0.29, 0.776, -0.813, -0.34, 0.28],
        lean: 0.184,
        look: 0.4,
      },
      0.135,
      (t) => {
        body.roll = t
      },
    )
    yield beat('stand', 1.08, { stand: 1, bend: 0.093 })
    yield* walk(false)
  }

  function* visitPoster() {
    yield* depart(posterPath)
    yield beat('lookAtFrame', 0.61, { gaze: 1, bend: 0.027 })
    yield beat('posterStare', 2.5, {})
    yield beat('raiseFinger', 0.81, { point: 1, bend: 0.092, gaze: 0.33 })
    emitCue('frameNudge')
    yield move('straightenFrame', 0.29, {}, 0, (t) => {
      props.frame.rotation.z = -0.006 * Math.sin(PI * t)
    })
    yield beat('lowerFinger', 0.7, { point: 0, gaze: 1, bend: 0.044 })
    emitCue('posterReply')
    yield beat('posterReply', 2.16, {})
    yield beat('accept', 0.33, { nod: 1 })
    yield beat('resign', 0.62, { nod: 0, gaze: 0, bend: 0.142 })
    body.yaw += 2 * PI
    yield* returnToDesk(false)
  }

  function* perform(interrupt: boolean, interrupted: () => void): Generator<Step> {
    yield* depart(coolerPath)
    const arrival = papers.serial()
    const newPaper = () => papers.serial() !== arrival
    yield beat('reachDispenser', 0.99, { crouch: 0.93, bend: 0.824, reach: 1, turn: -0.21 })
    held = true
    emitCue('cupDispense')
    yield beat('pullCup', 0.33, { crouch: 1 }, [tube[0], 0.372, tube[2] + 0.066])
    yield beat('clearDispenser', 0.49, { turn: -0.26 }, [tube[0], 0.43, z + 0.376])
    yield beat('underTap', 0.43, { crouch: 0.99, bend: 0.36, press: 0.93 }, tap)
    yield beat('openTap', 0.18, { press: 1 })
    emitCue('waterPour')
    for (let i = 0; i < 3; i++) {
      emitCue('coolerGlug')
      const pour = move('waterPour', 0.59, {}, 0, (_, p) => {
        body.fill = flowing = (i + p) / 3
      })
      yield { ...pour, until: newPaper }
      if (newPaper()) break
    }
    flowing = 0
    yield beat('withdrawCup', newPaper() ? 0.15 : 0.38, { press: 0, crouch: 0.81 }, out)
    if (!newPaper()) {
      yield {
        ...beat('standWithCup', 0.83, { crouch: 0, bend: 0.065, yaw: 1.39, turn: 0 }, chest),
        until: newPaper,
      }
    }
    if (!newPaper()) yield beat('hesitate', 0.19, { lift: 0.08 })
    if (interrupt && !newPaper()) papers.spawnPapers(1)
    if (!interrupt && !newPaper()) {
      for (const step of drink()) {
        yield { ...step, until: newPaper }
        if (newPaper()) break
      }
    }
    const angry = interrupt || newPaper()
    if (angry) {
      interrupted()
      emitCue('coolerAngry')
      yield beat(
        'whipAround',
        0.255,
        {
          yaw: 0.57,
          turn: -0.38,
          crouch: 0,
          anger: 1,
          bend: -0.037,
          sip: 0,
          lift: 0.42,
          gaze: 0,
        },
        chest,
      )
      yield beat('seethe', 1.57, { bend: 0.058, lift: 1.48, tremble: 1 })
    }
    const drop: Point = [x + 0.057, angry ? 0.991 : 0.851, -1.862]
    emitCue('cupCrumple')
    yield beat('crumple', angry ? 0.137 : 0.44, { crush: 1 }, drop)
    if (body.fill > 0) water.spill(drop)
    body.fill = 0
    yield beat(angry ? 'splash' : 'resignation', 0.52, { lift: 0.7 })
    if (angry) yield beat('glare', 0.86, { lift: 1.13, tremble: 0.63 })
    held = false
    water.release(drop)
    yield beat('dropCup', 0.69, { reach: 0, lift: 0, crush: 0, turn: 0, tremble: 0 })
    yield* returnToDesk(angry)
  }

  function* returnToDesk(angry: boolean) {
    yield* walk(true, angry)
    yield beat('sit', angry ? 0.38 : 0.98, { stand: 0, anger: 0, bend: 0 })
    if (angry) {
      emitCue('chairCreak')
      yield move('sitImpact', 0.31, {}, 0, (_, p) => {
        pose.hunch = -0.049 * sin(PI * p)
        pose.nod = 0.182 * sin(PI * p)
      })
    }
    emitCue('chairRoll')
    yield move(
      'rollIn',
      0.81,
      { right: restRight, left: restLeft, lean: 0.048, look: 0 },
      0.138,
      (t) => {
        body.roll = 1 - t
      },
    )
    away = false
  }

  function legs() {
    const { stand, stride, crouch } = body
    const bend = 0.161 + 0.697 * crouch
    const hip = stand * (1.49 - bend)
    const knee = stand * (2 * bend - 1.49)
    let height = 0
    for (const side of [-1, 1]) {
      const leg = side > 0 ? leftLeg : rightLeg
      const step = stride * side
      const swing = Math.max(0, -side * body.swing)
      leg.hip.rotation.x = hip - step * 0.204 - swing * (0.25 + 0.37 * body.anger)
      leg.knee.rotation.x = knee - side * stand * 0.157 + (0.516 + 0.39 * body.anger) * swing
      const pitch = leg.hip.rotation.x + leg.knee.rotation.x
      leg.foot.rotation.x = -pitch
      const thigh = leg.knee.position.clone().applyQuaternion(leg.hip.quaternion)
      const shin = leg.foot.position.clone().applyAxisAngle(new T.Vector3(1, 0, 0), pitch)
      const floor = 0.055 - thigh.y - shin.y
      leg.hip.position.y = floor
      height = Math.max(height, floor)
    }
    worker.pelvis.position.y = height
    for (const leg of [leftLeg, rightLeg]) {
      leg.hip.position.y = 0.002 + (leg.hip.position.y - height) * (1 - Math.abs(body.swing))
    }
  }

  const feet = [leftLeg.foot, rightLeg.foot]
  function placeFeet() {
    if (!away) return []
    const { roll, stand, yaw, press } = body
    root.position.copy(path.getPointAt(body.walk))
    root.position.z += (1 - roll) * 0.277 - roll * (1 - stand) * 0.303
    root.position.x -= 0.165 * press
    root.rotation.y = yaw
    legs()
    return feet
  }

  function draw(time: number) {
    const cup = new T.Vector3(...location)
    for (const { shadow } of soles) shadow.visible = away
    if (!away) {
      water.draw(cup, 0, 0, 0, 0, false)
      return
    }
    const { roll, stand, stride, yaw, crouch, reach, press, sip, anger, crush, gaze } = body
    base.position.z -= roll * 0.626
    placeFeet()
    for (const { leg, shadow } of soles) {
      leg.foot.getWorldPosition(shadow.position)
      shadow.material.opacity =
        0.77 * stand * Math.exp(-15 * Math.max(0, shadow.position.y - 0.055))
      shadow.position.y = 0.002
      shadow.rotation.set(-PI / 2, yaw, 0, 'YXZ')
    }
    const tremor = body.tremble * sin(time * 51)
    const poster = path === posterPath
    torso.rotation.set(
      lerp(torso.rotation.x, body.bend, stand),
      body.turn,
      stride * (0.041 - 0.026 * anger) + tremor * 0.017,
      'YXZ',
    )
    head.rotation.x = lerp(
      head.rotation.x,
      0.23 + crouch * 0.24 - sip * 0.355 - gaze * 0.728 + body.nod * 0.184,
      stand,
    )
    head.rotation.y = lerp(head.rotation.y, -0.31 * anger + (poster ? 0 : 0.68 * gaze), stand)
    head.rotation.z = lerp(head.rotation.z, -0.06, stand)
    worker.mouth.scale.x *= 1 + 0.23 * anger
    worker.mouth.scale.y *= 1 - 0.36 * anger
    for (const side of [-1, 1]) {
      const eye = side > 0 ? worker.left : worker.right
      const shoulder = side > 0 ? worker.leftShoulder : worker.rightShoulder
      shoulder.position.y += body.lift * 0.041 + tremor * 0.008
      eye.brow.rotation.z = side * anger * 0.76
      eye.brow.position.set(side * 0.02 * anger, -0.009 * anger, 0.008 * anger)
      eye.pupil.position.x = lerp(eye.pupil.position.x, -0.011 * anger, stand)
      eye.pupil.position.y = lerp(eye.pupil.position.y, 0.009 * gaze, stand)
      eye.lid.rotation.x -= anger * 0.45
    }
    const mouth = head.localToWorld(new T.Vector3(0, -0.113, 0.139))
    const tilt = sip ** 3 * 1.184
    mouth.add(new T.Vector3(0.042, -0.054, 0).applyAxisAngle(new T.Vector3(0, 0, 1), tilt))
    cup.lerp(mouth, smoothstep(sip, 0, 0.82))
    water.draw(cup, tilt, body.fill, flowing, crush, held)
    for (const side of [-1, 1]) {
      const left = side > 0
      const wrist: HandPose = left ? pose.left : pose.right
      const swing = -side * stride
      const target = new T.Vector3(wrist[0], wrist[1], wrist[2])
      const hanging = root.localToWorld(
        new T.Vector3(
          side * 0.243,
          worker.pelvis.position.y - 0.03 + 0.06 * Math.abs(swing),
          0.151 + 0.22 * swing,
        ),
      )
      target.lerp(hanging, stand)
      const elbow = root.localToWorld(
        new T.Vector3(side * 0.278, worker.pelvis.position.y + 0.206, 0.01 + 0.133 * swing),
      )
      const grip = left ? press : reach
      const point = left ? 0 : body.point
      const goal = left
        ? new T.Vector3(x + 0.012, 0.81 + 0.28 * (1 - press), z + 0.293)
        : cup.clone().add(new T.Vector3(-0.057 - crush * 0.016, -0.008 - crush * 0.008, 0.039))
      target.lerp(goal, grip)
      const shoulder = left ? worker.leftShoulder : worker.rightShoulder
      const bent = shoulder.getWorldPosition(new T.Vector3()).lerp(target, 0.5)
      bent.y -= 0.097 + 0.138 * sip
      bent.z += left ? -0.061 : 0.119
      elbow.lerp(bent, grip)
      const angle = new T.Euler(1.38, yaw, side * -1.23, 'YXZ')
      const hand = new T.Quaternion().setFromEuler(angle)
      const hold = new T.Euler(left ? 0.13 : 0, left ? 2.46 : 1.83, left ? 0 : -1.41, 'YXZ')
      hand.slerp(new T.Quaternion().setFromEuler(hold), grip)
      if (point) {
        target.lerp(new T.Vector3(frame.x - 0.018, frame.y - 0.536, frame.z + 0.043), body.point)
        elbow.lerp(new T.Vector3(frame.x + 0.044, 1.18, frame.z + 0.334), body.point)
        hand.slerp(new T.Quaternion().setFromEuler(new T.Euler(-1.32, PI, PI, 'YXZ')), body.point)
      }
      const arm = left ? worker.reachLeft : worker.reachRight
      arm(
        [
          ...target.toArray(),
          wrist[3],
          lerp(wrist[4], 0.31 + 0.47 * anger + 0.44 * crush + 0.62 * point, stand),
        ],
        0,
        hand,
        elbow,
        stand,
      )
      if (point) worker.point(body.point)
    }
  }

  return {
    perform,
    visitPoster,
    placeFeet,
    draw,
    update: water.update,
    water,
    count: water.count,
    opacity: water.opacity,
  }
}
