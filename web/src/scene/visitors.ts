import * as T from 'three'
import type { createAirplane } from './airplane'
import { createCoolerWoman, createSuitMan } from './coworkers'
import { createDelivery } from './delivery'
import type { createDesk } from './desk'
import { createJanitor } from './janitor'
import type { Step } from './ritual'
import { createVisitorRig, type VisitorKind } from './visitorRig'
import type { createWater } from './water'

const kinds: VisitorKind[] = ['janitor', 'coolerWoman', 'suitMan', 'deliveryGuy']

export function createVisitors(
  scene: T.Scene,
  desk: ReturnType<typeof createDesk>,
  water: ReturnType<typeof createWater>,
  airplanes: ReturnType<typeof createAirplane>,
) {
  function create(kind: VisitorKind) {
    const rig = createVisitorRig(scene, kind)
    const make = {
      janitor: () => createJanitor(rig, water, airplanes),
      coolerWoman: () => createCoolerWoman(rig, water),
      deliveryGuy: () => createDelivery(rig, desk),
      suitMan: () => createSuitMan(rig),
    }
    return { rig, act: make[kind](), kind }
  }
  const hasDebris = () => water.count() > 0 || airplanes.count() > 0
  const cast = new Map<VisitorKind, ReturnType<typeof create>>()
  const requests: VisitorKind[] = []
  let bag: VisitorKind[] = []
  let previous: VisitorKind | undefined
  let current: ReturnType<typeof create> | undefined
  let sequence: Generator<Step>
  let step: Step | undefined
  let time = 0
  let next = T.MathUtils.randFloat(12, 20)

  function choose(): VisitorKind {
    if (!bag.length) bag = kinds.filter((k) => k !== 'janitor' || hasDebris())
    const available = bag.filter((k) => k !== previous)
    return available[T.MathUtils.randInt(0, available.length - 1)]
  }

  function start(kind: VisitorKind) {
    current = cast.get(kind) ?? create(kind)
    cast.set(kind, current)
    previous = kind
    current.rig.group.visible = true
    sequence = current.act.perform()
    step = sequence.next().value
    step?.run(0)
    next = T.MathUtils.randFloat(22, 40)
  }

  function update(dt: number, blocked: boolean, pauseRotation: boolean) {
    if (!current && !pauseRotation) next -= dt
    if (!current && !blocked) {
      const request = requests.shift()
      if (request) start(request)
      else if (next <= 0 && !pauseRotation) start(choose())
    }
    if (!current || !step) return
    time += dt
    const done = time + 1e-9 >= step.duration
    step.run(done ? 1 : time / step.duration)
    if (done) {
      time = 0
      step = sequence.next().value
      if (!step) {
        current.rig.group.visible = false
        current = undefined
        bag = bag.filter((k) => k !== previous && (k !== 'janitor' || hasDebris()))
      }
    }
  }
  return {
    update,
    draw(time: number) {
      current?.rig.draw(time)
      current?.act.draw()
    },
    active: () => current?.kind,
    triggerVisitor(kind: VisitorKind, blocked: boolean) {
      if (!kinds.includes(kind)) return
      if (current || blocked || requests.length) requests.push(kind)
      else start(kind)
    },
    getVisitorState: () => ({
      active: current?.kind ?? null,
      phase: step?.phase ?? 'idle',
      position: current?.rig.root.position.toArray() ?? null,
      cupsRemaining: water.count(),
      airplanesRemaining: airplanes.count(),
    }),
  }
}
