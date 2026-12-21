import * as T from 'three'
import type { createAirplane } from './airplane'
import type { createBasket } from './basket'
import { createCoolerWoman, createSuitMan } from './coworkers'
import { createDelivery } from './delivery'
import type { createDesk } from './desk'
import type { Fluorescent } from './fluorescent'
import { createRepair } from './repair'
import { createJanitor } from './janitor'
import type { Step } from './ritual'
import { createTrashVisit } from './trashVisit'
import { createVisitorRig, type VisitorKind } from './visitorRig'
import type { createWater } from './water'

export type Visit = VisitorKind | 'janitorTrash'
const kinds: Visit[] = ['janitor', 'coolerWoman', 'suitMan', 'deliveryGuy']

export function createVisitors(
  scene: T.Scene,
  desk: ReturnType<typeof createDesk>,
  water: ReturnType<typeof createWater>,
  airplanes: ReturnType<typeof createAirplane>,
  fixture: Fluorescent,
  basket: ReturnType<typeof createBasket>,
) {
  function create(kind: Visit) {
    const rig = createVisitorRig(scene, kind === 'janitorTrash' ? 'janitor' : kind)
    const make = {
      repairGuy: () => createRepair(rig, fixture),
      janitorTrash: () => createTrashVisit(rig, basket),
      janitor: () => createJanitor(rig, water, airplanes),
      coolerWoman: () => createCoolerWoman(rig, water),
      deliveryGuy: () => createDelivery(rig, desk),
      suitMan: () => createSuitMan(rig),
    }
    return { rig, act: make[kind](), kind }
  }
  const hasDebris = () => water.count() > 0 || airplanes.count() > 0
  const cast = new Map<Visit, ReturnType<typeof create>>()
  const requests: Visit[] = []
  let bag: Visit[] = []
  let previous: Visit | undefined
  let current: ReturnType<typeof create> | undefined
  let sequence: Generator<Step>
  let step: Step | undefined
  let time = 0
  let next = T.MathUtils.randFloat(12, 20)

  function choose(): Visit {
    if (!bag.length) bag = kinds.filter((k) => k !== 'janitor' || hasDebris())
    const available = bag.filter((k) => k !== previous)
    return available[T.MathUtils.randInt(0, available.length - 1)]
  }

  function start(kind: Visit) {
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
    if (fixture.due()) triggerVisitor('repairGuy', blocked)
    if (!current && !pauseRotation && !fixture.reserved()) next -= dt
    if (!current && !blocked) {
      const request = !fixture.reserved() || requests[0] === 'repairGuy'
        ? requests.shift()
        : undefined
      if (request) start(request)
      else if (basket.isFull() && !fixture.reserved()) start('janitorTrash')
      else if (next <= 0 && !pauseRotation && !fixture.reserved()) start(choose())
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
  function triggerVisitor(kind: Visit, blocked: boolean) {
    if (kind === 'repairGuy') {
      if (current?.kind === kind || requests.includes(kind)) return
      fixture.dispatch()
      if (current || blocked) requests.unshift(kind)
      else start(kind)
    } else if (kind === 'janitorTrash' || kinds.includes(kind)) {
      if (current || blocked || requests.length || fixture.reserved()) requests.push(kind)
      else start(kind)
    }
  }

  return {
    update,
    draw(time: number) {
      current?.rig.draw(time)
      current?.act.draw()
    },
    placeFeet: () => current?.rig.placeFeet() ?? [],
    active: () => current?.kind,
    doorGlance() {
      if (current?.kind !== 'deliveryGuy' && current?.kind !== 'suitMan') return 0
      const distance = Math.abs(current.rig.root.position.x - 7)
      return 1 - T.MathUtils.smoothstep(distance, 1.42, 2.76)
    },
    triggerVisitor,
    getVisitorState: () => ({
      active: current?.kind ?? null,
      phase: step?.phase ?? 'idle',
      position: current?.rig.root.position.toArray() ?? null,
      cupsRemaining: water.count(),
      airplanesRemaining: airplanes.count(),
    }),
  }
}
