import * as T from 'three'
import { basketZ, createBasket, pulledX, rimHeight, stowedX } from './basket'
import type { HandPose } from './character'
import { emitCue } from './cues'
import { joint } from './model'
import type { createPaperFeed } from './paper'
import { restLeft, restRight, type createRitual } from './ritual'

const chairBack = 2.44
const besideBasket = pulledX + 0.54
const behindDesk = stowedX + 0.54
const raisedLeft: HandPose = [0.216, 0.949, -0.312, -0.24, 0.24]
const raisedRight: HandPose = [-0.232, 0.928, -0.321, 0.34, 0.22]

function rim(x: number): HandPose {
  return [x + 0.162, rimHeight + 0.037, basketZ - 0.111, -1.13, 0.84]
}

export function createTrashOverflow(
  scene: T.Scene,
  papers: ReturnType<typeof createPaperFeed>,
  ritual: ReturnType<typeof createRitual>,
) {
  const { move, pose } = ritual
  const basket = createBasket(scene)
  const sheaf = joint(scene, 'discardedForms')

  function slide(pull: boolean) {
    emitCue(pull ? 'trashPullOut' : 'trashPushBack')
    return move(
      pull ? 'trashPullOut' : 'trashPushBack',
      pull ? 1.04 : 0.85,
      {
        slide: pull ? besideBasket : behindDesk,
        right: rim(pull ? pulledX : stowedX),
        left: [(pull ? besideBasket : behindDesk) + 0.228, 0.791, -0.694, 0.12, 0.37],
      },
      0,
      (t) => basket.slide(pull ? t : 1 - t),
    )
  }

  function* perform(lookAtCamera: (weight: number) => void) {
    yield move(
      'sizeUpInbox',
      0.67,
      {
        turn: 0.31,
        look: 0.97,
        tilt: -0.105,
        lean: 0.074,
        nod: 0.11,
        right: restRight,
      },
      0.068,
    )
    emitCue('trashDeepSigh')
    yield move('trashShudder', 1.62, { lean: 0.205, nod: 0.194, tilt: -0.16 }, 0, (_, p) => {
      const dread = Math.sin(p * Math.PI)
      pose.sigh = dread
      pose.hunch = dread * (0.054 + 0.014 * Math.sin(p * 61))
      pose.tilt += dread * Math.sin(p * 57) * 0.039
    })
    emitCue('chairRoll')
    yield move(
      'backFromDesk',
      0.79,
      {
        chair: chairBack,
        turn: -0.32,
        tilt: 0,
        look: -0.84,
        nod: 0.16,
        left: [0.241, 0.865, -0.782, -0.29, 0.21],
        right: [-0.326, 0.863, -0.738, -0.7, 0.33],
      },
      0.1,
    )
    yield move('reachBehindDesk', 0.72, {
      slide: behindDesk,
      bend: 0.46,
      lean: 0.42,
      nod: 0.29,
      turn: -0.42,
      right: rim(stowedX),
      left: [-0.267, 0.791, -0.694, 0.12, 0.37],
    })
    yield slide(true)
    papers.holdFeed()
    yield move(
      'listen',
      0.69,
      {
        bend: 0,
        turn: 0,
        lean: 0.028,
        nod: -0.13,
        look: 0,
        right: [-1.55, 0.76, -0.826, 0.2, 0.2],
      },
      0.06,
    )
    yield move('checkHallway', 0.39, { turn: -0.53, look: -1.76, tilt: -0.08 })
    yield move('listen', 0.36, {})
    yield move('checkCooler', 0.54, { turn: 0.63, look: 1.88, tilt: 0.067 })
    yield move('listen', 0.29, {})
    yield move('checkCamera', 0.36, { turn: 0.15, look: 0.32, tilt: 0 }, 0, lookAtCamera)
    yield move('caught', 0.66, {})
    emitCue('chairRoll')
    yield move(
      'rollToInbox',
      1.04,
      {
        slide: 0,
        turn: 0.29,
        look: 0.83,
        nod: 0.106,
        lean: 0.12,
        right: [-0.204, 0.93, -0.758, 0.28, 0],
        left: [0.254, 0.946, -0.764, -0.21, 0],
      },
      0.081,
      (t) => lookAtCamera(1 - T.MathUtils.smoothstep(t, 0, 0.36)),
    )
    yield move('leanIn', 0.66, { chair: 0, left: raisedLeft, right: raisedRight }, 0.046)

    const pages = papers.scoop()
    const top = pages[pages.length - 1]
    const bottom = pages[0]
    const grip = top.y - bottom.y + 0.029
    const start = new T.Vector3(0.61, bottom.y, 0.035)
    sheaf.position.copy(start)
    sheaf.rotation.set(0, 0, 0)
    sheaf.scale.setScalar(1)
    for (const sheet of pages) sheaf.attach(sheet.page)
    yield move('scoopInbox', 0.66, {
      turn: 0.59,
      lean: 0.244,
      nod: 0.06,
      left: [top.x - 0.064, top.y + 0.024, top.z - 0.147, 0.37, 0.22],
      right: [0.302, 0.854, -0.141, 0.5, 0.34],
    })
    emitCue('paperSlide')
    yield move(
      'gatherPapers',
      0.76,
      {
        turn: 0.07,
        look: 0.16,
        lean: 0.136,
        left: [0.2, gathered.y + grip, -0.144, -0.49, 0.44],
        right: [-0.106, gathered.y + grip, -0.142, 0.58, 0.47],
      },
      0.037,
      (t) => {
        sheaf.position.lerpVectors(start, gathered, t)
        sheaf.rotation.x = 0.15 * t
      },
    )
    emitCue('chairRoll')
    yield move(
      'liftSheaf',
      0.74,
      {
        chair: chairBack,
        lean: 0.068,
        turn: -0.19,
        look: -0.73,
        left: [0.05, held.y + grip, -0.797, -0.79, 0.57],
        right: [-0.25, held.y + grip, -0.795, 0.63, 0.62],
      },
      0.028,
      (t) => {
        sheaf.position.lerpVectors(gathered, held, t)
        sheaf.position.y += Math.sin(t * Math.PI) * 0.028
      },
    )
    yield move(
      'carryToBasket',
      1.18,
      {
        slide: besideBasket,
        turn: -0.48,
        bend: 0.23,
        lean: 0.16,
        nod: 0.126,
        left: [-1.587, aboveBasket.y + grip, -0.632, -1.24, 0.61],
        right: [-1.87, aboveBasket.y + grip, -0.66, 0.41, 0.58],
      },
      0,
      (t) => {
        sheaf.position.lerpVectors(held, aboveBasket, t)
        sheaf.rotation.set(0.15 + t ** 3 * 0.42, -0.22 * t, 0.21 * t)
      },
    )
    emitCue('trashWhisper')
    yield move(
      'stuffPapers',
      0.52,
      {
        lean: 0.36,
        bend: 0.47,
        nod: 0.202,
        left: [-1.702, 0.718, -0.707, -1.23, 0.37],
        right: [-1.935, 0.729, -0.736, 0.56, 0.43],
      },
      0,
      (t) => {
        sheaf.position.lerpVectors(aboveBasket, release, t)
        sheaf.rotation.x = 0.57 + 0.7 * t
        sheaf.scale.x = 1 - 0.31 * t
      },
    )
    emitCue('trashPapersDump')
    yield move(
      'trashPapersDump',
      0.34,
      {
        right: [-1.808, 0.572, -0.716, -0.32, 0.18],
        left: [-1.513, 0.751, -0.754, -1.16, 0.19],
      },
      0,
      (_, p) => {
        sheaf.position.y = release.y - 0.302 * p * p
        sheaf.rotation.z = 0.21 + 0.35 * p
        sheaf.scale.z = 1 - 0.67 * p * p
      },
    )
    basket.fill(pages.length)
    for (const sheet of pages) sheet.dispose()
    yield move(
      'tampDown',
      0.49,
      {
        turn: -0.42,
        lean: 0.42,
        bend: 0.46,
        right: rim(pulledX),
        left: [besideBasket + 0.228, 0.791, -0.694, 0.12, 0.37],
      },
      0.09,
    )
    yield slide(false)
    yield move('sitStraight', 0.74, {
      slide: 0,
      bend: 0,
      lean: 0.028,
      turn: 0,
      nod: 0,
      look: 0,
      left: [0.22, 0.871, -0.735, -0.17, 0.28],
      right: [-0.21, 0.867, -0.732, 0.28, 0.31],
    })
    emitCue('chairRoll')
    yield move('returnToDesk', 0.78, { chair: 0, left: restLeft, right: restRight }, 0.156)
    papers.release()
  }
  return { perform, basket, state: basket.state }
}

const gathered = new T.Vector3(0.05, 0.863, -0.063)
const held = new T.Vector3(-0.1, 0.877, -0.708)
const aboveBasket = new T.Vector3(-1.736, 0.84, -0.572)
const release = new T.Vector3(pulledX, 0.716, basketZ)
