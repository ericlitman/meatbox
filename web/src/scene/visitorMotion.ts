import * as T from 'three'
import { emitCue } from './cues'
import type { Step } from './ritual'
import type { VisitorRig } from './visitorRig'

export type Stop = [number, number]
export const hallway: Stop[] = [
  [-4.3, -6.8],
  [-3.95, -3.56],
  [-3.34, -2.39],
]
export const sideHall: Stop[] = [
  [6.2, -0.2],
  [7.36, -0.246],
  [8.61, -0.56],
  [9.77, -1.133],
  [10.06, -2.56],
]
export const behind: Stop[] = [...hallway, [-2.52, -1.95], [-0.73, -1.89]]
export function beat(phase: string, duration: number, render: (t: number) => void): Step {
  return { phase, duration, run: (p) => render(T.MathUtils.smoothstep(p, 0, 1)) }
}

export function turn(rig: VisitorRig, yaw: number, duration = 0.62) {
  const from = rig.root.rotation.y
  const delta = Math.atan2(Math.sin(yaw - from), Math.cos(yaw - from))
  return beat('turn', duration, (t) => {
    rig.root.rotation.y = from + delta * t
    rig.pose.swing = 0.48 * Math.sin(2 * Math.PI * t)
  })
}

const gait = {
  repairGuy: { speed: 1.07, stride: 0.388, cue: 'footstep' },
  janitor: { speed: 0.92, stride: 0.363, cue: 'janitorFootstep' },
  coolerWoman: { speed: 1.08, stride: 0.404, cue: 'womanFootstep' },
  suitMan: { speed: 1.48, stride: 0.535, cue: 'suitFootstep' },
  deliveryGuy: { speed: 1.16, stride: 0.397, cue: 'footstep' },
} as const

export function* walk(
  rig: VisitorRig,
  phase: string,
  stops: Stop[],
  options: { enter?: boolean; speed?: number; push?: (distance: number) => void } = {},
): Generator<Step> {
  const { root, pose } = rig
  const path = new T.CatmullRomCurve3(stops.map(([x, z]) => new T.Vector3(x, 0, z)))
  const length = path.getLength()
  const { speed, stride, cue } = gait[rig.kind]
  const count = Math.max(2, Math.round(length / stride))
  const duration = length / (options.speed ?? speed) / count
  function heading(t: number) {
    const tangent = path.getTangentAt(t)
    return Math.atan2(tangent.x, tangent.z)
  }
  if (options.enter) {
    root.rotation.y = heading(0)
    root.position.copy(path.points[0])
  } else if (!options.push) yield turn(rig, heading(0), 0.47)
  pose.stepLength = length / (2 * count)
  for (let i = 0; i < count; i++) {
    if (options.push) emitCue('cartRoll')
    yield {
      phase,
      duration,
      run(p) {
        const n = i + p
        const t = n / count
        root.position.copy(path.getPointAt(t))
        root.rotation.y = heading(t)
        const side = i % 2 ? 1 : -1
        pose.stride = side * (1 - 2 * p) * Math.min(1, n, count - n)
        pose.swing = -side * Math.sin(p * Math.PI)
        options.push?.(length * t)
      },
    }
    emitCue(cue)
  }
}
