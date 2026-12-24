import * as T from 'three'
import { socket, type Fluorescent } from './fluorescent'
import { createVisitors, type Visit } from './visitors'
import { createAirplane } from './airplane'
import { createSeated } from './seated'
import type { createCharacter } from './character'
import { createCoolerTrip } from './coolerTrip'
import { emitCue } from './cues'
import { compression, desktop, stampHome, type createDesk } from './desk'
import { createInkMarks } from './ink'
import { contact, type Point } from './model'
import { createTrashOverflow } from './trashOverflow'
import { overflowThreshold, workZ, type createPaperFeed } from './paper'
import type { createProps } from './props'
import { onStamp, restLeft, restRight, type createRitual, type Step } from './ritual'

const acts = [
  'cameraStare',
  'foreheadStamp',
  'deskStamp',
  'foreheadDesk',
  'screamHands',
  'cooler',
  'paperAirplane',
  'stampConfession',
  'chairSpin',
  'posterStare',
] as const
const idleActs = ['fingerDrum', 'clockWatch', 'ceilingStare', 'tieTug'] as const
type IdleAct = (typeof idleActs)[number]
type Act = (typeof acts)[number]
export type Behavior =
  | IdleAct
  | Exclude<Act, 'cooler'>
  | 'waterCoolerCalm'
  | 'waterCoolerInterrupt'
  | 'trashOverflow'
  | 'callMaintenance'
export type Options = { paperBurstCount?: number }
const { randFloat, randInt, lerp, smoothstep } = T.MathUtils

export function createBehaviors(
  scene: T.Scene,
  camera: T.Camera,
  worker: ReturnType<typeof createCharacter>,
  desk: ReturnType<typeof createDesk>,
  props: ReturnType<typeof createProps>,
  papers: ReturnType<typeof createPaperFeed>,
  ritual: ReturnType<typeof createRitual>,
  fixture: Fluorescent,
  staring = false,
) {
  const { pose, move } = ritual
  const { head, neck, left, right } = worker
  const shadow = contact(desk.desk, [0, desktop + 0.0005, -0.134], 0.53, 0.42, 0)
  const marks = createInkMarks(head, desk.desk)
  const trash = createTrashOverflow(scene, papers, ritual)
  const trip = createCoolerTrip(scene, worker, props, papers, ritual)
  const paperAirplane = createAirplane(scene, papers, ritual)
  const visitors = createVisitors(scene, desk, trip.water, paperAirplane, fixture, trash.basket)
  const seated = createSeated(worker, ritual)
  const requests: { kind: Behavior; options?: Options }[] = []
  let active: Behavior | null = null
  let bag: Act[] = []
  let previous: Act | undefined
  let previousIdle: IdleAct | undefined
  let nextIdle = randFloat(6, 13)
  let next = randFloat(11, 18)
  let doorGlance = 0
  let stare = 0
  let twitch = 0
  let raised = 0
  let distance = 0
  let slump = 0
  let peek = 0
  let cover = 0
  let tremor = 0
  let tug = 0
  let breath = 0
  let shake = 0

  let lookUp = 0
  let disbelief = 0
  let palmUp = 0

  function* callMaintenance() {
    active = 'callMaintenance'
    const resume = { ...pose }
    yield move('lookAtBulb', 0.62, { turn: -0.48, lean: -0.047 }, 0, (t) => {
      lookUp = t
    })
    yield move('deadBulb', 0.74, {})
    yield move('disbelief', 1.32, { sigh: 1 }, 0, (_, p) => {
      disbelief = 0.26 * Math.sin(p * Math.PI * 4) * Math.sin(p * Math.PI)
    })
    yield move('pullHandBack', 0.72, {
      left: [0.35, 0.83, -0.575, 0, 0],
      turn: 0.22, lean: 0.1, nod: 0.24, look: 0.76, tilt: 0, sigh: 0,
    }, 0.075, (t) => {
      lookUp = 1 - t
    })
    yield move('underDesk', 0.49, {
      left: [0.386, 0.588, -0.542, 0, 0.12], lean: 0.18, bend: -0.12,
    }, 0, (t) => {
      palmUp = t
    })
    yield move('findSwitch', 0.36, { left: [0.385, 0.6, -0.418, 0, 0.1] })
    yield move('pressButton', 0.16, { left: [0.385, 0.637, -0.418, 0, 0.1] }, 0, (t) => {
      desk.button.position.y = -0.032 + 0.008 * t
    })
    fixture.press()
    yield move('holdButton', 0.25, {})
    yield move('releaseButton', 0.4, { left: [0.38, 0.587, -0.553, 0, 0] }, 0, (t) => {
      desk.button.position.y = -0.024 - 0.008 * smoothstep(t, 0, 0.18)
    })
    yield move('clearEdge', 0.47, { left: [0.34, 0.838, -0.574, 0, 0], bend: 0 }, 0, (t) => {
      palmUp = 1 - t
    })
    yield move('resumeWork', 0.72, resume, 0, (t) => {
      pose.left[1] += 0.071 * Math.sin(Math.PI * t)
    })
    active = null
  }

  function* stareForever() {
    active = 'cameraStare'
    emitCue('cameraStareStart')
    yield move('freeze', 0.24, {})
    yield move('turnToLens', 0.72, { turn: 0.115, nod: -0.06, look: 0, lean: 0.04 }, 0, (t) => {
      stare = t
    })
    while (true) yield move('eyeContact', 1, {})
  }

  function takeBreak() {
    if (staring) {
      const stampedPage = ritual.phase() === 'springBack' && pose.stamp[2] === workZ
      return stampedPage ? stareForever() : undefined
    }
    if (fixture.needsCall()) return callMaintenance()
  }

  function drawCall() {
    if (lookUp) {
      const target = socket.clone().sub(head.getWorldPosition(new T.Vector3()))
      const yaw = Math.atan2(target.x, target.z) + disbelief
      const pitch = -Math.atan2(target.y, Math.hypot(target.x, target.z))
      const aim = new T.Quaternion().setFromEuler(new T.Euler(pitch, yaw, -0.05, 'YXZ'))
      const inverse = neck.getWorldQuaternion(new T.Quaternion()).invert()
      head.quaternion.slerp(inverse.multiply(aim), lookUp)
    }
    if (palmUp) {
      const rotation = new T.Quaternion().setFromEuler(new T.Euler(0, 0, Math.PI))
      worker.reachLeft(pose.left, 0, rotation, new T.Vector3(0.41, 0.74, -0.635), palmUp)
    }
  }

  function* cameraStare() {
    emitCue('cameraStareStart')
    yield move('freeze', randFloat(0.38, 0.82), { right: restRight }, 0.07)
    yield move('turnToLens', 1.19, { turn: 0.115, nod: -0.06 }, 0, (t) => {
      stare = t
    })
    const duration = randFloat(3.5, 5)
    const flinch = randFloat(0.3, 0.72)
    let whisper = Math.random() < 0.16
    yield move('eyeContact', duration, {}, 0, (_, p) => {
      const age = (p - flinch) * duration
      twitch = smoothstep(age, 0, 0.042) - smoothstep(age, 0.054, 0.18)
      if (whisper && age > 0.2) {
        emitCue('cameraStareWhisper')
        whisper = false
      }
    })
    yield move('lookAway', 1.06, { turn: 0, nod: 0.08 }, 0, (t) => {
      stare = 1 - t
    })
    emitCue('cameraStareEnd')
  }

  function lookAtDoor() {
    const aim = new T.Quaternion().setFromEuler(new T.Euler(0.024, 1.514, -0.032, 'YXZ'))
    neck.rotation.y = lerp(neck.rotation.y, 0.41, doorGlance)
    const inverse = neck.getWorldQuaternion(new T.Quaternion()).invert()
    head.quaternion.slerp(inverse.multiply(aim), doorGlance)
    for (const eye of [left, right]) {
      eye.pupil.position.x = lerp(eye.pupil.position.x, 0.009, doorGlance)
      eye.pupil.position.y *= 1 - doorGlance
    }
  }

  function drawStare() {
    const direction = camera.position.clone().sub(head.getWorldPosition(new T.Vector3()))
    const yaw = Math.atan2(direction.x, direction.z)
    const pitch = 0.064 - Math.atan2(direction.y, Math.hypot(direction.x, direction.z))
    const aim = new T.Quaternion().setFromEuler(new T.Euler(pitch, yaw, -0.012, 'YXZ'))
    const inverse = neck.getWorldQuaternion(new T.Quaternion()).invert()
    head.quaternion.slerp(inverse.multiply(aim), stare)
    for (const eye of [left, right]) {
      eye.lid.rotation.x = lerp(
        eye.lid.rotation.x,
        -0.49 + (eye === left ? twitch * 0.43 : 0),
        stare,
      )
      eye.pupil.position.x = lerp(eye.pupil.position.x, eye === left ? -0.004 : 0.004, stare)
      eye.pupil.position.y = lerp(eye.pupil.position.y, 0.009, stare)
      eye.brow.position.y += 0.004 * stare
    }
  }

  function* spiral(forehead: boolean) {
    yield move('seizeStamp', 0.54, { right: onStamp(stampHome), look: -0.56 }, 0.094)
    const times = forehead ? randInt(2, 4) : randInt(3, 5)
    const high: Point = [-0.228, 1.083, -0.085]
    const grip = () => {
      pose.right = onStamp(pose.stamp, pose.depth)
    }
    yield move('windUp', 0.57, { stamp: high, nod: -0.086, turn: -0.093 }, 0.065, grip)
    if (forehead) {
      distance = 0.122
      yield move('aimAtForehead', 0.68, { nod: -0.36, look: 0.07, turn: 0.02 }, 0, (t) => {
        raised = t
      })
    }
    emitCue('spiralVocal')
    for (let i = 0; i < times; i++) {
      const strike: Point = [
        -0.292 + i * 0.084 + randFloat(-0.033, 0.033),
        desktop,
        (i % 2 ? 0.133 : 0.014) + randFloat(-0.048, 0.048),
      ]
      const speed = 1 - i * 0.092
      if (forehead) {
        yield move('swing', 0.16, {}, 0, (t) => {
          distance = 0.122 * (1 - t)
        })
        yield move('compress', 0.1, { depth: 1, nod: -0.401 })
        marks.forehead()
        emitCue('foreheadStampHit')
      } else {
        yield move(
          'slam',
          0.235 * speed,
          {
            stamp: strike,
            yaw: randFloat(-0.28, 0.28),
            nod: 0.114,
            look: strike[0],
            lean: 0.177,
          },
          0,
          grip,
        )
        yield move('compress', 0.11 * speed, { depth: 1, nod: 0.167 }, 0, grip)
        marks.desk(strike, pose.yaw)
        emitCue('deskStampHit')
      }
      yield move('impact', 0.137 * speed, {})
      if (forehead) {
        yield move('release', 0.144, { depth: 0, nod: -0.36 })
        yield move('recoil', 0.28, {}, 0, (t) => {
          distance = 0.122 * t
        })
      } else {
        yield move('release', 0.113, { depth: 0 }, 0, grip)
        yield move(
          'recoil',
          0.31 * speed,
          {
            stamp: [strike[0], 1.048, strike[2] - 0.09],
            nod: -0.05,
            lean: 0.052,
          },
          0,
          grip,
        )
      }
    }
    if (forehead) {
      yield move('lowerStamp', 0.77, { nod: -0.145, look: 0.32 }, 0, (t) => {
        raised = 1 - t
        grip()
      })
    }
    yield move('disbelief', randFloat(1.04, 1.66), forehead ? {} : { nod: 0.02, tilt: -0.17 })
    yield move(
      'replaceStamp',
      0.9,
      {
        stamp: stampHome,
        yaw: 0,
        look: -0.52,
        nod: 0.081,
        tilt: 0,
        turn: 0,
      },
      0.046,
      grip,
    )
  }

  function drawStamp() {
    for (const eye of [left, right]) {
      const flinch = pose.depth * raised
      eye.pupil.position.y = lerp(eye.pupil.position.y, 0.003, raised)
      eye.lid.rotation.x = lerp(eye.lid.rotation.x, 1.52, flinch)
      eye.pupil.scale.z *= 1 - 0.46 * flinch
    }
    const stamp = desk.stampRoot
    const normal = head.getWorldQuaternion(new T.Quaternion())
    const contact = head.localToWorld(new T.Vector3(0, 0.094, 0.128))
    normal.multiply(new T.Quaternion().setFromAxisAngle(new T.Vector3(1, 0, 0), 1.17))
    contact.add(new T.Vector3(0, distance, 0).applyQuaternion(normal))
    stamp.position.lerp(contact, raised)
    stamp.quaternion.slerp(normal, raised)
    const hand = stamp.localToWorld(new T.Vector3(-0.042, 0.251 - compression * pose.depth, 0))
    const wrist = new T.Vector3(pose.right[0], pose.right[1], pose.right[2]).lerp(hand, raised)
    const grip = stamp.quaternion
      .clone()
      .multiply(new T.Quaternion().setFromAxisAngle(new T.Vector3(0, 1, 0), 1.36))
    const elbow = new T.Vector3(-0.332, wrist.y - 0.197, wrist.z - 0.087)
    worker.reachRight([...wrist.toArray(), pose.right[3], 1], 0, grip, elbow, raised)
    desk.press(pose.depth)
  }

  function* collapse(options?: Options) {
    const count = options?.paperBurstCount
    const burst =
      count && Number.isInteger(count) && count >= 1 && count <= 6 ? count : randInt(1, 6)
    yield move('giveUp', 0.94, { right: restRight, lean: 0.13, sigh: 1, nod: 0.19 }, 0.043)
    yield move(
      'fall',
      0.44,
      {
        lean: 0.478,
        chair: 0.35,
        nod: 0.52,
        sigh: 0,
        left: [0.28, desktop + 0.025, -0.044, 0.44, 0],
        right: [-0.291, desktop + 0.025, -0.04, -0.68, 0],
      },
      0.042,
      (t) => {
        slump = t
      },
    )
    emitCue('foreheadDeskThud')
    papers.burst(burst)
    yield move('faceDown', 0.32, {})
    emitCue('collapseVocal')
    yield move('peek', 0.56, {}, 0, (t) => {
      peek = t
    })
    yield move('deluge', Math.max(1.23, burst * 0.64 - 0.68), {}, 0, (_, p) => {
      pose.sigh = Math.sin(p * 19) ** 2 * Math.sin(Math.PI * p)
    })
    yield move(
      'pushUp',
      1.36,
      { lean: 0.14, chair: 0, nod: 0.098, turn: 0.19, look: 0.83 },
      0,
      (t) => {
        slump = peek = 1 - t
      },
    )
    yield move('reckoning', 1.14, { tilt: -0.165 })
  }

  function drawCollapse() {
    const { torso } = worker
    const rotation = new T.Quaternion().setFromEuler(
      new T.Euler(1.944 - 1.16 * peek, 0.08, 1.51 * peek, 'ZXY'),
    )
    head.quaternion.slerp(
      neck.getWorldQuaternion(new T.Quaternion()).invert().multiply(rotation),
      slump,
    )
    const y = desktop + 0.201 - peek * 0.039 + pose.sigh * 0.005
    torso.position.y += (y - head.getWorldPosition(new T.Vector3()).y) * slump
    right.pupil.scale.z *= 1 - 0.55 * slump
    right.lid.rotation.x = lerp(right.lid.rotation.x, 1.47, slump)
    left.lid.rotation.x = lerp(left.lid.rotation.x, 1.47 - 1.83 * peek, slump)
    left.pupil.position.x = -0.012 * peek
    left.pupil.position.y = 0.001 - 0.008 * peek
    worker.reachLeft(pose.left)
    worker.reachRight(pose.right)
  }

  function* scream() {
    yield move('brace', 0.53, { right: restRight, nod: 0.14, lean: 0.078 }, 0.06)
    yield move('buryFace', 0.43, { lean: 0.192, nod: 0.072 }, 0, (t) => {
      cover = t
    })
    emitCue('screamIntoHands')
    yield move('screamIntoHands', randFloat(1.8, 2.4), {}, 0, (_, p) => {
      tremor = Math.sin(p * Math.PI) ** 0.43
    })
    emitCue('regainComposure')
    yield move('handsDown', 0.24, { lean: 0.113, nod: 0 }, 0, (t) => {
      cover = 1 - t
    })
    yield move('shakeHead', 0.94, {}, 0, (_, p) => {
      shake = Math.sin(p * Math.PI * 5) * Math.sin(p * Math.PI)
    })
    yield* straightenTie()
    yield move('deepBreath', 1.6, { lean: 0.01 }, 0, (_, p) => {
      breath = Math.sin(Math.PI * p) ** 2
    })
  }

  function* straightenTie() {
    yield move('gripTie', 0.45, { nod: 0.126 }, 0, (t) => {
      tug = t
    })
    yield move('straightenTie', 0.43, { tilt: 0.11, nod: -0.03 })
    yield move('letGo', 0.4, { tilt: 0 }, 0, (t) => {
      tug = 1 - t
    })
  }

  function drawScream(time: number) {
    const { torso } = worker
    torso.position.y += breath * 0.034 + tremor * Math.sin(time * 48) * 0.01
    head.rotation.y += shake * 0.69 + tremor * 0.052 * Math.sin(time * 66)
    torso.rotation.z += 0.019 * tremor * Math.sin(time * 49)
    for (const side of [-1, 1]) {
      const eye = side > 0 ? left : right
      eye.lid.rotation.x = lerp(eye.lid.rotation.x, 1.57, cover)
      const shoulder = side > 0 ? worker.leftShoulder : worker.rightShoulder
      shoulder.position.y += cover * 0.048 + breath * 0.022
      const palm = head.localToWorld(new T.Vector3(side * 0.054, -0.111, 0.17))
      const wrist = side > 0 ? pose.left : pose.right
      const target = new T.Vector3(wrist[0], wrist[1], wrist[2]).lerp(palm, cover)
      const rotation = head.getWorldQuaternion(new T.Quaternion())
      rotation.multiply(
        new T.Quaternion().setFromEuler(new T.Euler(-1.52, -side * 0.22, side * 0.092, 'ZYX')),
      )
      rotation.multiply(new T.Quaternion().setFromAxisAngle(new T.Vector3(0, 0, 1), Math.PI))
      const reach = side > 0 ? worker.reachLeft : worker.reachRight
      const elbow = new T.Vector3(side * 0.227, desktop + 0.04, -0.262)
      reach([...target.toArray(), wrist[3], cover * 0.18], 0, rotation, elbow, cover)
    }
  }

  function drawTie() {
    const { torso, tie } = worker
    tie.rotation.z = pose.tilt * tug
    tie.position.x = 0.498 * tie.rotation.z
    const target = torso.localToWorld(new T.Vector3(-0.047, 0.42 + pose.tilt * 0.41, 0.29))
    const wrist = new T.Vector3(pose.right[0], pose.right[1], pose.right[2]).lerp(target, tug)
    worker.reachRight([...wrist.toArray(), 0.22 + tug * 1.27, 0.88 * tug])
  }

  function* idleEpisode(kind: IdleAct) {
    active = previousIdle = kind
    switch (kind) {
      case 'fingerDrum':
        yield* seated.drum()
        break
      case 'clockWatch':
        yield* seated.swivelChair(false)
        break
      case 'ceilingStare':
        yield* seated.ceiling()
        break
      case 'tieTug':
        yield move('loosenCollar', 0.59, { right: restRight, nod: -0.165 }, 0.05, (t) => {
          tug = t
        })
        emitCue('sigh')
        yield move('pullTie', 0.85, { tilt: -0.164, nod: -0.26, sigh: 1 })
        yield move('releaseTie', 0.57, { tilt: 0, nod: 0.067 }, 0, (t) => {
          tug = 1 - t
        })
    }
    yield compose()
    active = null
    nextIdle = randFloat(9, 17)
    next = Math.max(next, randFloat(1, 3))
  }

  function* episode(kind: Behavior, options?: Options): Generator<Step> {
    active = kind
    switch (kind) {
      case 'paperAirplane':
        yield* paperAirplane.perform()
        break
      case 'stampConfession':
        yield* seated.confess()
        break
      case 'chairSpin':
        yield* seated.swivelChair(true)
        break
      case 'posterStare':
        yield* trip.visitPoster()
        break
      case 'trashOverflow':
        yield* trash.perform((weight) => {
          stare = weight
        })
        yield* straightenTie()
        break
      case 'cameraStare':
        yield* cameraStare()
        break
      case 'foreheadStamp':
        yield* spiral(true)
        break
      case 'deskStamp':
        yield* spiral(false)
        break
      case 'foreheadDesk':
        yield* collapse(options)
        break
      case 'screamHands':
        yield* scream()
        break
      case 'waterCoolerCalm':
      case 'waterCoolerInterrupt':
        yield* trip.perform(kind === 'waterCoolerInterrupt', () => {
          active = 'waterCoolerInterrupt'
        })
    }
    yield compose()
    active = null
    next = randFloat(12, 22)
  }

  function compose() {
    return move(
      'compose',
      0.61,
      {
        left: restLeft,
        right: restRight,
        lean: 0.012,
        turn: 0,
        nod: 0,
        tilt: 0,
        sigh: 0,
        look: -0.07,
      },
      0.046,
    )
  }

  function needsRoom(kind: Behavior | Act | null) {
    return (
      kind === 'cooler' ||
      kind === 'waterCoolerCalm' ||
      kind === 'waterCoolerInterrupt' ||
      kind === 'trashOverflow' ||
      kind === 'chairSpin' ||
      kind === 'clockWatch' ||
      kind === 'posterStare'
    )
  }

  function schedule(dt: number, reduced: boolean) {
    const request = requests[0]
    const reserved = request && needsRoom(request.kind)
    const blocked = needsRoom(active)
    fixture.update(dt, !reduced && !blocked && !visitors.active() && !staring)
    visitors.update(dt, blocked, reduced || reserved || staring)
    const visitor = visitors.active()
    doorGlance = T.MathUtils.damp(doorGlance, active ? 0 : visitors.doorGlance(), 11, dt)
    trip.update(dt)
    if (staring) return
    if (!active) {
      next -= dt
      nextIdle -= dt
    }
    if (!ritual.idle()) return
    const { stackCount, queueCount } = papers.state()
    if (fixture.needsCall()) return callMaintenance()
    const busy = visitor || fixture.reserved()
    if (visitor === 'janitorTrash' || visitor === 'deliveryGuy' || (busy && reserved)) return
    if (stackCount >= overflowThreshold && !busy) {
      if (request?.kind === 'trashOverflow') requests.shift()
      return episode('trashOverflow')
    }
    if (request?.kind === 'trashOverflow') {
      if (queueCount < overflowThreshold) papers.burst(overflowThreshold - queueCount)
      return
    }
    if (request) {
      if (request.kind === 'foreheadDesk' && !papers.roomForBurst()) return
      requests.shift()
      const idle = idleActs.find((act) => act === request.kind)
      if (idle) return idleEpisode(idle)
      previous =
        request.kind === 'waterCoolerCalm' || request.kind === 'waterCoolerInterrupt'
          ? 'cooler'
          : acts.find((act) => act === request.kind)
      return episode(request.kind, request.options)
    }
    if (stackCount <= 2 && nextIdle <= 0) {
      const available = idleActs.filter(
        (act) => act !== previousIdle && (!busy || !needsRoom(act)),
      )
      return idleEpisode(available[randInt(0, available.length - 1)])
    }
    if (next > 0) return
    const eligible = (act: Act) =>
      act !== previous &&
      (!busy || !needsRoom(act)) &&
      (act !== 'foreheadDesk' || papers.roomForBurst())
    if (!bag.length) bag = [...acts]
    const choices = bag.filter(eligible)
    if (!choices.length) return
    previous = choices[randInt(0, choices.length - 1)]
    bag = bag.filter((act) => act !== previous)
    if (previous !== 'cooler') return episode(previous)
    return episode(Math.random() < 0.67 ? 'waterCoolerInterrupt' : 'waterCoolerCalm')
  }

  function draw(time: number) {
    if (doorGlance > 0.001) lookAtDoor()
    if (active === 'callMaintenance') drawCall()
    if (stare) drawStare()
    if (raised) drawStamp()
    shadow.material.opacity = 0.69 * slump ** 7
    if (slump) drawCollapse()
    if (active === 'screamHands') drawScream(time)
    if (tug) drawTie()
    seated.draw()
    if (visitors.active() !== 'coolerWoman') trip.draw(time)
    visitors.draw(time)
  }
  return {
    schedule,
    updateWreckage(dt: number) {
      if (paperAirplane.count()) {
        paperAirplane.update(dt, [...visitors.placeFeet(), ...trip.placeFeet()])
      }
    },
    takeBreak,
    draw,
    active: () => active,
    triggerBehavior(kind: Behavior, options?: Options) {
      if (kind === 'callMaintenance') fixture.triggerBulbOutage()
      else requests.push({ kind, options })
    },
    triggerVisitor(kind: Visit) {
      visitors.triggerVisitor(kind, needsRoom(active))
    },
    litter: trip.water.litter,
    getVisitorState: visitors.getVisitorState,
    getTrashState: trash.state,
    getCupCount: trip.count,
    getPuddleOpacity: trip.opacity,
    getForeheadMarkOpacity: marks.opacity,
    getStampCounts: marks.counts,
  }
}
