import * as T from 'three'
import type { createCharacter } from './character'
import { emitCue } from './cues'
import { stampHome } from './desk'
import { onStamp, restLeft, restRight, type createRitual } from './ritual'

export function createSeated(
  worker: ReturnType<typeof createCharacter>,
  ritual: ReturnType<typeof createRitual>,
) {
  const { move, pose } = ritual
  let seatedBack = 0
  let swivel = 0
  let lift = 0
  let tap = 0
  let blink = 0

  function* drum() {
    yield move('restHands', 0.47, { left: restLeft, right: restRight, nod: 0.077 }, 0.06)
    for (const duration of [0.53, 0.41, 0.46, 0.88, 0.38, 0.43]) {
      yield move('liftFinger', duration - 0.1, {}, 0, (t) => {
        tap = 0.48 * t
      })
      yield move('fingerTap', 0.1, {}, 0, (t) => {
        tap = 0.48 * (1 - t)
      })
      emitCue('fingerTap')
    }
  }

  function* ceiling() {
    yield move('leanBack', 1.36, { nod: -1.13, lean: -0.12, look: 0, right: restRight }, 0.064)
    yield move('ceilingStare', 2.45, {}, 0, (_, p) => {
      blink = T.MathUtils.smoothstep(p, 0.28, 0.42) - T.MathUtils.smoothstep(p, 0.58, 0.81)
    })
    yield move('slump', 0.92, { nod: 0.17, lean: 0.09, sigh: 1 })
  }

  function* swivelChair(spin: boolean) {
    emitCue('chairRoll')
    yield move(
      'pushBack',
      0.96,
      {
        chair: 2.28,
        lean: -0.036,
        look: 0,
        left: [0.173, 0.635, -0.933, -0.14, 0.18],
        right: [-0.173, 0.635, -0.933, 0.14, 0.18],
      },
      0.184,
      (t) => {
        seatedBack = t
      },
    )
    emitCue('chairCreak')
    if (spin) {
      yield move('liftFeet', 0.39, {}, 0, (t) => {
        lift = t
      })
      let spoke = false
      yield move('chairSpin', 4.84, {}, 0, (_, p) => {
        swivel = Math.PI * 2 * T.MathUtils.smoothstep(p, 0, 1)
        if (!spoke && p >= 0.64) {
          emitCue('chairWhee')
          spoke = true
        }
      })
      swivel = 0
      yield move('plantFeet', 0.26, {}, 0, (t) => {
        lift = 1 - t
      })
      emitCue('footstep')
      yield move('dizzy', 0.87, {}, 0, (_, p) => {
        pose.tilt = 0.153 * Math.sin(p * Math.PI * 2) * (1 - p)
      })
    } else {
      yield move('turnToClock', 1.13, { turn: -0.36, look: -1.51, nod: -0.5 }, 0, (t) => {
        swivel = -1.81 * t
      })
      yield move('clockWatch', 2.52, {})
      emitCue('clockWatch')
      yield move('turnAway', 1.13, { turn: 0, look: 0, nod: 0.135, sigh: 1 }, 0, (t) => {
        swivel = -1.81 * (1 - t)
      })
    }
    emitCue('chairRoll')
    yield move(
      'pullIn',
      0.96,
      {
        chair: 0,
        lean: 0.078,
        left: restLeft,
        right: restRight,
      },
      0.184,
      (t) => {
        seatedBack = 1 - t
      },
    )
  }

  function* confess() {
    const grip = () => {
      pose.right = onStamp(pose.stamp, pose.depth)
    }
    yield move('pickUpStamp', 0.54, { right: onStamp(stampHome), look: -0.61 }, 0.086)
    yield move(
      'studyStamp',
      1.11,
      {
        stamp: [-0.149, 1.045, -0.015],
        yaw: -0.39,
        turn: -0.082,
        look: -0.56,
        tilt: 0.17,
        nod: -0.081,
        lean: -0.045,
      },
      0.041,
      grip,
    )
    yield move('inspectDie', 0.84, { yaw: 0.17, tilt: -0.08 }, 0, grip)
    yield move('clickStamp', 0.45, { depth: 1 }, 0, grip)
    emitCue('stampInkPress')
    yield move('releaseStamp', 0.33, { depth: 0 }, 0, grip)
    emitCue('stampWhisper')
    yield move('stampConfession', 2.18, { tilt: 0.126, nod: -0.037 }, 0, grip)
    yield move('realization', 0.83, { look: 0.097, tilt: 0 })
    yield move(
      'putDownStamp',
      0.93,
      {
        stamp: stampHome,
        yaw: 0,
        look: -0.51,
        nod: 0.132,
        turn: 0,
        lean: 0.036,
      },
      0.046,
      grip,
    )
  }

  function draw() {
    if (tap) worker.reachLeft(pose.left, tap)
    if (blink) {
      for (const eye of [worker.left, worker.right]) {
        eye.lid.rotation.x = T.MathUtils.lerp(eye.lid.rotation.x, 1.52, blink)
        eye.pupil.scale.z *= 1 - blink * 0.49
      }
    }
    if (!seatedBack) return
    const { root, leftLeg, rightLeg } = worker
    root.rotation.y = worker.swivel.rotation.y = swivel
    for (const leg of [leftLeg, rightLeg]) {
      leg.hip.rotation.x = -0.217 * lift
      leg.knee.rotation.x = 0.37 * lift
      leg.foot.rotation.x = -0.27 * lift
    }
    for (const side of [-1, 1]) {
      const hand = side < 0 ? pose.right : pose.left
      const wrist = root.localToWorld(new T.Vector3(hand[0], hand[1], hand[2] - root.position.z))
      const elbow = root.localToWorld(new T.Vector3(side * 0.247, 0.756, 0.033))
      const reach = side < 0 ? worker.reachRight : worker.reachLeft
      reach([...wrist.toArray(), hand[3] + swivel, hand[4]], 0, undefined, elbow, seatedBack)
    }
  }

  return { draw, drum, ceiling, swivelChair, confess }
}
