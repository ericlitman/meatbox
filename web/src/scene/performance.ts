import * as T from 'three'
import type { createCharacter } from './character'
import { rimGrip, type Pose } from './ritual'

export function poseHands(worker: ReturnType<typeof createCharacter>, pose: Pose) {
  worker.reachLeft(pose.left)
  if (pose.palmUp) {
    const pitch = 0.292 * rimGrip(pose.pad) * pose.palmUp
    const grip = new T.Euler(pitch, pose.right[3], Math.PI * pose.palmUp, 'YXZ')
    worker.reachRight(pose.right, 0, new T.Quaternion().setFromEuler(grip))
  } else worker.reachRight(pose.right)
}

export function createPerformance(
  worker: ReturnType<typeof createCharacter>,
  dim: (amount: number) => void,
) {
  let blink = 2.53
  let flicker = T.MathUtils.randFloat(14, 34)
  let glance = -2
  let direction = -1
  let previous = ''
  let nextGlance = 4

  function update(time: number, phase: string) {
    if (time > blink + 0.5) blink = time + T.MathUtils.randFloat(1.85, 5.6)
    if (time > flicker + 0.14) flicker = time + T.MathUtils.randFloat(23, 52)
    if (phase !== previous && (phase === 'exhale' || phase === 'idle') && time > nextGlance) {
      glance = time + (phase === 'idle' ? 0.15 : 0.4)
      direction = Math.random() < 0.53 ? -1 : 1
      nextGlance = time + T.MathUtils.randFloat(24, 51)
    }
    previous = phase
  }

  function draw(pose: Pose, time: number, phase: string, reduced: boolean) {
    const { root, neck, torso, head, base, swivel } = worker
    const smooth = T.MathUtils.smoothstep
    const breath = Math.sin(time * 1.45 + 0.21 * Math.sin(time * 0.69))
    const age = time - glance
    const gaze = smooth(age, 0, 0.49) - smooth(age, 0.87, 1.38)
    const droop = smooth(age, 1, 1.41) - smooth(age, 1.41, 1.94)
    const rise = breath * 0.006 - pose.sigh * 0.015
    base.position.x = pose.slide
    base.position.z = -0.65 - 0.248 * pose.chair
    root.position.set(pose.slide, 0, base.position.z + 0.035)
    root.rotation.y = 0
    worker.pelvis.position.y = 0.52
    worker.tie.position.x = worker.tie.rotation.z = 0
    head.position.set(0, 0.196, 0.059)
    for (const leg of [worker.leftLeg, worker.rightLeg]) {
      leg.hip.position.y = 0.002
      leg.hip.rotation.x = leg.knee.rotation.x = leg.foot.rotation.x = 0
    }
    swivel.rotation.y = pose.turn * 0.32
    torso.position.y = rise
    torso.rotation.set(
      pose.lean + 0.008 * breath,
      pose.turn + direction * gaze * 0.28,
      pose.bend - pose.turn * 0.24,
      'XYZ',
    )
    neck.rotation.set(
      0.048 + pose.nod * 0.48 - gaze * 0.29,
      gaze * direction * 0.54,
      pose.tilt * 0.24,
    )
    head.rotation.set(
      0.206 + pose.nod + droop * 0.146 - gaze * 0.54 + 0.01 * Math.sin(time * 2.3),
      pose.look * 0.58 + direction * gaze * 0.97 + 0.024 * Math.sin(time * 1.07),
      -0.047 + pose.tilt + 0.017 * Math.sin(time * 1.37),
      'YXZ',
    )
    worker.leftShoulder.position.y = 0.493 + pose.hunch + 0.64 * rise
    worker.rightShoulder.position.y = 0.493 + pose.hunch + 0.61 * rise - pose.depth * 0.021
    const reading = phase === 'review'
    for (const eye of [worker.left, worker.right]) {
      const offset = eye === worker.left ? 0.033 : 0
      const age = time - blink - offset
      const closed = smooth(age, 0, 0.11) - smooth(age, 0.175, 0.44)
      const tracking = reading ? pose.scan * 0.021 - 0.011 : pose.look * 0.014
      eye.pupil.position.x = tracking + direction * gaze * 0.012
      eye.pupil.position.y = Math.min(0.014, gaze * 0.012 - pose.nod * 0.034)
      eye.pupil.scale.z = 1 - 0.35 * closed
      eye.lid.rotation.x = 0.126 + offset + 1.34 * closed + 0.09 * droop - 0.19 * gaze
      eye.brow.rotation.z = eye.brow.position.x = eye.brow.position.z = 0
      eye.brow.position.y = (offset ? 0.06 : -0.022) * pose.tilt + gaze * 0.005
    }
    poseHands(worker, pose)
    const dip = smooth(time - flicker, 0, 0.038) - smooth(time - flicker, 0.038, 0.14)
    dim(reduced ? 0 : 0.085 * dip)
  }
  function startle(age: number) {
    if (age >= 3.25) return
    const { head, neck, torso } = worker
    const ease = (start: number, end: number) => T.MathUtils.smoothstep(age, start, end)
    const jolt = ease(0, 0.1) - ease(0.1, 0.38)
    const glance = ease(0.1, 0.39) - 2 * ease(0.64, 0.99) + ease(1.25, 1.68)
    const up = ease(1.33, 1.73) - ease(2.03, 2.44)
    const shake = Math.sin((age - 2.32) * 18) * (ease(2.32, 2.51) - ease(2.66, 3.04))
    const weight = ease(0, 0.16) - ease(2.74, 3.25)
    torso.position.y += 0.034 * jolt
    neck.rotation.y += 0.21 * glance
    const target = new T.Euler(
      -torso.rotation.x - neck.rotation.x - 0.19 * jolt - 0.21 * up + 0.06,
      0.68 * glance + 0.123 * shake,
      0.058 * glance - 0.062 * up,
      'YXZ',
    )
    head.quaternion.slerp(new T.Quaternion().setFromEuler(target), weight)
  }
  return { update, draw, startle }
}
