import * as T from 'three'
import { createBarrel } from './barrel'
import { basketZ, rimHeight, stowedX, type createBasket } from './basket'
import { emitCue } from './cues'
import { beat, hallway, turn, walk, type Stop } from './visitorMotion'
import type { VisitorRig } from './visitorRig'

const { PI, sin, cos } = Math
const { lerp, smoothstep, clamp } = T.MathUtils
const parkX = -2.255
const parkZ = -0.72
const reach = 0.685
const pulled = -1.56
const stance = -1.19
const dumpYaw = Math.atan2(parkX - pulled, parkZ - stance)

export function createTrashVisit(rig: VisitorRig, waste: ReturnType<typeof createBasket>) {
  const { root, pose, grip } = rig
  const { bin, wheels, trash } = createBarrel(rig.group)
  const { basket, scraps, shadow } = waste
  const cascade = scraps.map((sheet) => {
    const copy = sheet.clone()
    bin.add(copy)
    return copy
  })
  let pushing = 1
  let holding = 0

  function draw() {
    for (const side of [-1, 1]) {
      if (pushing) {
        const rim = rig.world(side * 0.195, 0.91, reach - 0.237)
        grip(side, rim, pushing, 0.73, 0, root.rotation.y, 1)
      }
      if (holding) {
        const rim = basket.localToWorld(new T.Vector3(side * 0.173, rimHeight - 0.027, 0))
        grip(side, rim, holding, 0.54 - basket.rotation.x, -side * 1.35)
      }
    }
  }

  function* roll(phase: string, path: Stop[], enter = false) {
    yield* walk(rig, phase, path, {
      enter,
      push(distance) {
        bin.position.copy(rig.world(0, 0, reach))
        bin.rotation.y = root.rotation.y + (enter ? 0 : PI)
        for (const wheel of wheels) wheel.rotation.x = (enter ? distance : -distance) / 0.039
      },
    })
  }

  function slide(t: number) {
    const shift = 2 * PI * t
    pose.treads[0] = 0.037 * Math.max(0, sin(shift))
    pose.treads[1] = 0.037 * Math.max(0, -sin(shift))
    root.position.x = lerp(stowedX, pulled, t)
    waste.slide(t, pulled)
  }

  function crouch(t: number) {
    pose.crouch = t
    pose.bend = 0.835 * t
    pose.nod = 0.23 * t
  }

  function lift(t: number) {
    const pivot = smoothstep(t, 0.33, 1)
    const rise = smoothstep(t, 0, 0.73)
    crouch(1 - rise)
    shadow.visible = t === 0
    root.rotation.y = dumpYaw * pivot
    basket.rotation.set(0, root.rotation.y, 0, 'YXZ')
    basket.position.copy(rig.world(0, 0.963 * rise, lerp(basketZ - stance, 0.531, rise)))
  }

  function tip(angle: number, shake = 0) {
    const t = smoothstep(angle, 0, PI)
    const distance = lerp(0.531, 0.78, t) + 0.16 * sin(angle)
    const height = rimHeight + 0.963 + 0.074 * sin(angle) + shake
    basket.rotation.x = angle
    const baseY = height - rimHeight * cos(angle)
    const baseZ = distance - rimHeight * sin(angle)
    basket.position.copy(rig.world(0, baseY, baseZ))
    pose.bend = 0.162 * t
    pose.nod = 0.17 * t
  }

  function* dump() {
    yield beat('liftBasket', 1.28, lift)
    yield beat('tipBasket', 0.78, (t) => tip(PI * t))
    emitCue('trashPapersDump')
    emitCue('wireRattle')
    const origins: T.Vector3[] = []
    yield {
      phase: 'trashPapersDump',
      duration: 1.34,
      run(p: number) {
        const shake = sin(6 * PI * p) * sin(PI * p)
        tip(PI + 0.16 * shake, 0.048 * shake)
        trash.position.y = 0.075 * smoothstep(p, 0.26, 0.94)
        for (const [i, sheet] of cascade.entries()) {
          const t = clamp((p - 0.61 * i / (cascade.length - 1)) / 0.39, 0, 1)
          if (!t) continue
          const scrap = scraps[scraps.length - 1 - i]
          if (!origins[i]) {
            origins[i] = bin.worldToLocal(scrap.getWorldPosition(new T.Vector3()))
            sheet.visible = true
            scrap.visible = false
            if (i === cascade.length - 1) waste.empty()
          }
          const a = i * 2.4
          const r = 0.167 * Math.sqrt(i / cascade.length)
          const start = origins[i]
          sheet.position.set(
            lerp(start.x, r * sin(a), t) + 0.046 * sin(PI * t) * cos(a),
            lerp(start.y, 0.785 + 0.048 * sin(a), 0.33 * t + 0.67 * t * t),
            lerp(start.z, r * cos(a), t),
          )
          sheet.rotation.set(PI + t * (PI + 0.57 * sin(a)), a + 4 * t, 0.56 * cos(a))
        }
      },
    }
    yield beat('rightBasket', 0.69, (t) => tip(PI * (1 - t)))
    yield beat('lowerBasket', 1.18, (t) => lift(1 - t))
  }

  function* perform() {
    waste.topUp()
    trash.position.y = 0
    for (const sheet of cascade) sheet.visible = false
    yield* roll('enter', [
      ...hallway,
      [parkX, -1.925],
      [parkX, parkZ - reach],
    ], true)
    yield beat('park', 0.36, (t) => { pushing = 1 - t })
    yield* walk(rig, 'approachBasket', [
      [parkX, parkZ - reach],
      [-1.58, -1.425],
      [stowedX, stance],
    ], { speed: 0.72 })
    yield turn(rig, 0)
    yield beat('reachBasket', 0.84, (t) => {
      crouch(t)
      holding = t
    })
    emitCue('trashPullOut')
    yield beat('trashPullOut', 0.94, slide)
    yield* dump()
    emitCue('trashPushBack')
    yield beat('trashPushBack', 0.84, (t) => slide(1 - t))
    yield beat('standUp', 0.81, (t) => {
      crouch(1 - t)
      holding = 1 - t
      pose.turn = 1.065 * t
    })
    yield beat('knowingStare', 1.84, (t) => { pose.nod = 0.056 * t })
    yield beat('lookAway', 0.44, (t) => {
      pose.turn = 1.065 * (1 - t)
      pose.nod = 0.056 * (1 - t)
    })
    const start: Stop = [parkX, parkZ + reach]
    yield* walk(rig, 'returnToBarrel', [
      [stowedX, stance],
      [-1.514, -0.826],
      [-1.574, -0.157],
      start,
    ])
    yield turn(rig, -PI)
    yield beat('gripBarrel', 0.41, (t) => { pushing = t })
    yield* roll('exit', [start, [parkX, -0.85], [-2.77, -1.79], ...hallway.slice().reverse()])
  }
  return { perform, draw }
}
