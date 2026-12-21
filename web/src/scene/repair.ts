import * as T from 'three'
import { emitCue } from './cues'
import { createTube, socket, type Fluorescent } from './fluorescent'
import { createLadder, depth, rise, run } from './ladder'
import { beat, hallway, turn, walk, type Stop } from './visitorMotion'
import type { VisitorRig } from './visitorRig'

const { lerp, smoothstep } = T.MathUtils
const heading = 1.83
const forward = new T.Vector3(Math.sin(heading), 0, Math.cos(heading))
const base = new T.Vector3(socket.x, 0, socket.z).addScaledVector(forward, 0.08)
const start = depth + 0.23
const approach = base.clone().addScaledVector(forward, -start)
const route: Stop[] = [...hallway, [-3.16, -1.36], [approach.x, approach.z]]

export function createRepair(rig: VisitorRig, fixture: Fluorescent) {
  const { group, root, pose, world, grip } = rig
  const ladder = createLadder(group)
  const fresh = createTube(group, 0xf9f9ed)
  fresh.glass.emissiveIntensity = 0.41
  const dead = createTube(group, 0x565957)
  let planted = 0
  let opened = 0
  let reach = 0
  let removed = false
  let installed = false
  let raise = 0
  let twist = 0

  function* climb(up: boolean) {
    const steps = [0, 1, 2, 3, 4, 4]
    const distance = (n: number) => n ? depth + 0.074 - run * n : start
    for (let i = 0; i < 5; i++) {
      const index = up ? i : 4 - i
      const leg = index % 2
      const from = steps[index]
      const to = steps[index + 1]
      const trail = index ? steps[index - 1] : 0
      yield beat(up ? 'climb' : 'descend', 0.49, (progress) => {
        const t = up ? progress : 1 - progress
        const shift = smoothstep(t, 0.16, 1)
        const step = lerp(trail, from, shift)
        const d = lerp(distance(trail), distance(from), shift)
        root.position.copy(base).addScaledVector(forward, -d)
        pose.elevation = step * rise
        pose.treads[leg] = lerp(trail, to, t) * rise + Math.sin(t * Math.PI) * 0.079
        pose.footing[leg] = d - lerp(distance(trail), distance(to), smoothstep(t, 0.28, 1))
        pose.footing[1 - leg] = d - distance(from)
        pose.bend = 0.085 * Math.sin(Math.PI * t)
        pose.nod = up ? -0.48 : 0.31
      })
      emitCue('ladderStep')
    }
  }

  function* perform() {
    removed = installed = false
    yield* walk(rig, 'bringLadder', route, { enter: true })
    yield turn(rig, heading)
    yield beat('plantLadder', 0.91, (t) => {
      planted = t
      pose.crouch = 0.58 * t
    })
    emitCue('ladderSet')
    yield beat('unfold', 0.93, (t) => {
      opened = t
      pose.crouch = 0.58 * (1 - t)
      pose.nod = -0.48 * t
    })
    yield* climb(true)
    yield beat('reachBulb', 0.87, (t) => {
      pose.nod = -0.48 - 0.89 * t
      pose.bend = -0.14 * t
      reach = t
    })
    yield beat('twistOut', 0.46, (t) => { twist = t })
    removed = true
    fixture.remove()
    yield beat('removeBulb', 1.08, (t) => {
      reach = twist = 1 - t
    })
    yield beat('liftReplacement', 1.21, (t) => { raise = t })
    yield beat('twistIn', 0.42, (t) => { twist = t })
    installed = true
    fixture.install()
    yield beat('testBulb', 1.15, (t) => {
      raise = twist = 1 - t
      pose.nod = -1.37 + 1.68 * t
      pose.bend = -0.14 * (1 - t)
    })
    yield* climb(false)
    yield beat('foldLadder', 0.94, (t) => {
      opened = 1 - t
      pose.crouch = 0.58 * t
    })
    emitCue('ladderFold')
    yield beat('liftLadder', 0.82, (t) => {
      planted = 1 - t
      pose.crouch = 0.58 * (1 - t)
      pose.nod = 0.31 * (1 - t)
    })
    yield* walk(rig, 'takeLadder', route.slice().reverse())
    fixture.leave()
  }

  function draw() {
    const { hinge } = ladder
    const yaw = root.rotation.y
    const height = pose.elevation
    const bounce = Math.abs(pose.swing) * 0.026
    const side = installed ? -1 : 1
    hinge.position.copy(world(0.39 * side, 0, 0.076)).lerp(base, planted)
    hinge.rotation.y = lerp(yaw + Math.PI / 2, heading, planted)
    ladder.open(opened, (0.17 + bounce) * (1 - planted))
    const handle = hinge.localToWorld(new T.Vector3(-0.214, -0.57, -0.055))
    const front = hinge.localToWorld(new T.Vector3(side * 0.235, -0.53, -0.032))
    handle.lerp(front, planted)
    const rail = hinge.localToWorld(new T.Vector3(side * 0.234, -0.186, -0.102))
    handle.lerp(rail, opened)
    const atTop = smoothstep(height, 0, rise * 1.8)
    handle.lerp(world(side * 0.31, height + 0.99, 0.19), atTop)
    const old = dead.tube
    const replacement = fresh.tube
    old.visible = removed
    replacement.visible = !installed
    const carry = world(-0.356, height + 0.961 + bounce, 0.174)
    const axis = new T.Quaternion().setFromEuler(new T.Euler(0, yaw - Math.PI / 2, 0.36, 'YXZ'))
    const flat = new T.Quaternion()
    const away = world(0.38, height + 1, 0.18)
    const lift = (tube: T.Group, from: T.Vector3, progress: number, side: number) => {
      tube.position.copy(from).lerp(socket, progress)
      tube.position.z += side * 0.19 * Math.sin(Math.PI * progress)
      tube.quaternion.copy(axis).slerp(flat, smoothstep(progress, 0, 0.7))
      tube.rotateX(twist * progress * Math.PI / 2)
    }
    lift(old, away, reach, -1)
    lift(replacement, carry, raise, 1)
    const left = removed ? old.position : handle.lerp(socket, reach)
    const right = installed ? handle.lerp(socket, raise) : replacement.position
    grip(1, left, 1, -reach * 1.46, -1.32 + twist * reach)
    grip(-1, right, 1, -raise * 1.46, 1.32 - twist * raise)
  }

  return { perform, draw }
}
