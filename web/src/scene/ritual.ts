import * as T from 'three'
import type { HandPose } from './character'
import { emitCue } from './cues'
import { compression, desktop, drawerZ, padHeight, stampHome, type createDesk } from './desk'
import type { Point } from './model'
import { pageY, skew, workZ, type Sheet, type createPaperFeed } from './paper'

const mix = T.MathUtils.lerp
const ease = (t: number) => T.MathUtils.smootherstep(t, 0, 1)
const padHome: Point = [-0.295, 0.691, drawerZ + 0.117]
const padClear: Point = [-0.322, desktop + 0.218, -0.525]
const padRaised: Point = [-0.321, desktop + 0.187, -0.218]
const padDesk: Point = [-0.321, desktop, -0.147]
export const restLeft: HandPose = [0.232, desktop + 0.025, -0.151, -0.27, 0]
export const restRight: HandPose = [-0.395, desktop + 0.025, -0.205, 0.22, 0]
const drawerTravel = 0.246
const lidAngle = Math.PI + 0.127
const stampGagScale = 1 / 1.1

export function onStamp([x, y, z]: Point, depth = 0): HandPose {
  const yaw = T.MathUtils.lerp(-1.12, 0.18, T.MathUtils.smoothstep(x, stampHome[0], -0.37))
  return [
    x - 0.041 * Math.sin(yaw),
    y + 0.257 - depth * compression,
    z - 0.041 * Math.cos(yaw),
    yaw,
    1,
  ]
}

export function rimGrip([, y, z]: Point) {
  return z < -0.435 ? 0 : 1 - T.MathUtils.smoothstep(y, desktop + 0.025, desktop + 0.071)
}

function underPad(pad: Point): HandPose {
  const [x, y, z] = pad
  const rim = rimGrip(pad)
  const drawer = z < -0.435 ? 1 - T.MathUtils.smoothstep(y, desktop + 0.041, padClear[1]) : 0
  const yaw = (-Math.PI / 2) * drawer
  const reach = mix(0.076, 0.167, rim) + 0.055 * drawer
  return [x - reach * Math.sin(yaw), y - 0.029 + rim * 0.056, z - reach * Math.cos(yaw), yaw, 0.05]
}

function onDrawer(open: number): HandPose {
  return [-0.304, 0.721, drawerZ - drawerTravel * open - 0.149, 0, 0.58]
}

function onLid([x, y, z]: Point, angle: number): HandPose {
  return [
    x,
    y + padHeight + 0.042 + Math.sin(angle) * 0.103,
    z - 0.056 - Math.cos(angle) * 0.103,
    0,
    0.18,
  ]
}

function storedPad(open: number): Point {
  return [padHome[0], padHome[1], padHome[2] - drawerTravel * open]
}

function between(from: Point, to: Point, t: number, lift: number): Point {
  return [mix(from[0], to[0], t), mix(from[1], to[1], t) + lift, mix(from[2], to[2], t)]
}

function hand(a: HandPose, b: HandPose, t: number, lift: number): HandPose {
  return [
    mix(a[0], b[0], t),
    mix(a[1], b[1], t) + lift,
    mix(a[2], b[2], t),
    mix(a[3], b[3], t),
    mix(a[4], b[4], t),
  ]
}

function initialPose() {
  return {
    left: restLeft,
    right: onStamp(stampHome),
    stamp: stampHome,
    depth: 0,
    yaw: 0,
    pad: padHome,
    palmUp: 0,
    drawer: 0,
    lid: 0,
    chair: 0,
    slide: 0,
    bend: 0,
    hunch: 0,
    lean: 0,
    turn: 0,
    tilt: 0,
    look: -0.08,
    scan: 0,
    sigh: 0,
    nod: 0,
  }
}

export type Pose = ReturnType<typeof initialPose>
export type Step = {
  phase: string
  duration: number
  run: (progress: number) => void
  until?: () => boolean
}

export function createRitual(
  desk: ReturnType<typeof createDesk>,
  papers: ReturnType<typeof createPaperFeed>,
) {
  const pose = initialPose()

  function move(
    phase: string,
    duration: number,
    target: Partial<Pose>,
    lift = 0,
    action?: (t: number, progress: number) => void,
  ): Step {
    const a = { ...pose }
    const b = { ...pose, ...target }
    return {
      phase,
      duration,
      run(progress) {
        const t = ease(progress)
        const arc = Math.sin(t * Math.PI) * lift
        pose.left = hand(a.left, b.left, t, target.left ? arc : 0)
        pose.right = hand(a.right, b.right, t, target.right ? arc : 0)
        pose.pad = between(a.pad, b.pad, t, target.pad ? arc : 0)
        pose.stamp = between(a.stamp, b.stamp, t, target.stamp ? arc : 0)
        for (const key of [
          'depth',
          'yaw',
          'drawer',
          'lid',
          'palmUp',
          'chair',
          'slide',
          'bend',
          'hunch',
          'lean',
          'turn',
          'tilt',
          'look',
          'scan',
          'sigh',
          'nod',
        ] as const) {
          pose[key] = mix(a[key], b[key], t)
        }
        action?.(t, progress)
      },
    }
  }

  function drawer(open: 0 | 1) {
    return move(open ? 'drawerOpen' : 'drawerClose', 0.56 * stampGagScale, {
      drawer: open,
      right: onDrawer(open),
      pad: storedPad(open),
    })
  }

  function lid(open: boolean) {
    return move(
      open ? 'inkPadOpen' : 'inkPadClose',
      0.64 * stampGagScale,
      { lid: open ? lidAngle : 0 },
      0,
      () => {
        pose.right = onLid(pose.pad, pose.lid)
      },
    )
  }

  function carryPad(to: Point, lift = 0) {
    return move('carryInkPad', 0.59 * stampGagScale, { pad: to }, lift, () => {
      pose.right = underPad(pose.pad)
    })
  }

  function carryStamp(to: Point, yaw = 0) {
    return move('carryStamp', 0.65 * stampGagScale, { stamp: to, yaw }, 0.103, () => {
      pose.right = onStamp(pose.stamp)
    })
  }

  function* press(onPaper: boolean, sheet: Sheet) {
    const phase = onPaper ? 'stampPaperThud' : 'stampInkPress'
    yield move('poise', (onPaper ? 0.45 : 0.19) * stampGagScale, { nod: -0.036 })
    yield move(phase, (onPaper ? 0.19 : 0.32) * stampGagScale, {
      depth: 1,
      right: onStamp(pose.stamp, 1),
      nod: 0.075,
    })
    if (onPaper) sheet.imprint()
    emitCue(phase)
    yield move(phase, 0.19 * stampGagScale, {})
    yield move('springBack', 0.23 * stampGagScale, { depth: 0, right: onStamp(pose.stamp), nod: 0 })
  }

  function* process(sheet: Sheet) {
    const grip: HandPose = [sheet.x - 0.09, sheet.y + 0.024, sheet.z - 0.167, 0.32, 0]
    const corner: HandPose = [0.165, pageY + 0.024, workZ - 0.139, -0.29, 0]
    yield move('reachInbox', 0.74, { left: grip, turn: 0.28, lean: 0.112, look: 0.61 }, 0.089)
    emitCue('paperSlide')
    yield move('paperSlide', 0.86, { left: corner, turn: 0, look: 0, lean: 0.068 }, 0, (t) => {
      sheet.slide(t)
      pose.left[1] = sheet.page.position.y + 0.024
    })
    papers.release()
    yield move(
      'flatten',
      0.52,
      {
        right: [-0.12, pageY + 0.024, -0.164, 0.2, 0],
        lean: 0.135,
        look: -0.14,
      },
      0.074,
    )
    const tilt = Math.random() < 0.5 ? 0.106 : -0.104
    yield move('review', T.MathUtils.randFloat(2.2, 4.2), {}, 0, (_, p) => {
      pose.scan = ease(p * 2.5) - ease((p - 0.4) * 11) + ease((p - 0.5) * 2.38)
      pose.nod = 0.074 * ease((p - 0.4) * 7)
      pose.tilt = tilt * ease((p - 0.42) * 4)
    })
    emitCue('chairCreak')
    yield move(
      'chairBack',
      0.74 * stampGagScale,
      {
        chair: 1,
        lean: 0.02,
        turn: -0.165,
        look: -0.34,
        right: [-0.335, 0.89, -0.59, 0.12, 0.16],
        left: [0.216, desktop + 0.025, -0.33, -0.28, 0],
        tilt: 0,
        nod: 0.095,
        scan: 0,
      },
      0.155,
    )
    yield move('reachDrawer', 0.34 * stampGagScale, { right: onDrawer(0) })
    emitCue('drawerOpen')
    yield drawer(1)
    yield move(
      'reachInkPad',
      0.56 * stampGagScale,
      {
        right: underPad(pose.pad),
        palmUp: 1,
        lean: 0.065,
      },
      0.17,
    )
    yield carryPad(padClear)
    yield carryPad(padRaised, 0.046)
    yield carryPad(padDesk)
    yield move(
      'reachLid',
      0.44 * stampGagScale,
      {
        right: onLid(padDesk, 0),
        palmUp: 0,
        lean: 0.136,
        nod: 0.038,
      },
      0.081,
    )
    yield lid(true)
    emitCue('inkPadOpen')
    yield move('gripStamp', 0.58 * stampGagScale, { right: onStamp(stampHome), look: -0.23 }, 0.115)
    yield carryStamp([padDesk[0], desktop + padHeight, padDesk[2]])
    yield* press(false, sheet)
    yield carryStamp(stampHome)
    yield move('reachLid', 0.55 * stampGagScale, { right: onLid(padDesk, lidAngle), look: -0.36 }, 0.115)
    yield lid(false)
    emitCue('inkPadClose')
    yield move('gripPad', 0.44 * stampGagScale, { right: underPad(padDesk), palmUp: 1 }, 0.081)
    yield carryPad(padRaised)
    yield carryPad(padClear, 0.049)
    yield carryPad(storedPad(1))
    yield move('reachDrawer', 0.42 * stampGagScale, { right: onDrawer(1), palmUp: 0, lean: 0.014 }, 0.143)
    emitCue('drawerClose')
    yield drawer(0)
    yield move('clearDrawer', 0.31 * stampGagScale, { right: [-0.33, 0.92, -0.59, 0.2, 0.17] })
    emitCue('chairCreak')
    yield move(
      'chairForward',
      0.72 * stampGagScale,
      {
        chair: 0,
        turn: 0,
        lean: 0.061,
        nod: 0,
        left: corner,
        right: onStamp(stampHome),
        look: 0,
      },
      0.077,
    )
    yield carryStamp([0, pageY, workZ], skew)
    yield* press(true, sheet)
    yield carryStamp(stampHome)
    yield move(
      'reachToFile',
      0.58,
      {
        left: restLeft,
        right: [-0.053, pageY + 0.024, -0.115, 0, 0],
      },
      0.085,
    )
    emitCue('paperSlide')
    yield move(
      'slideToSlot',
      0.96,
      {
        right: [-0.528, pageY + 0.027, -0.087, -0.16, 0],
        look: -0.68,
        turn: -0.37,
        lean: 0.18,
      },
      0,
      (t) => {
        const lift = 0.046 * Math.sin(Math.PI * t)
        sheet.page.position.set(-0.64 * t, pageY + 0.003 * t + lift, mix(workZ, 0.097, ease(t * 2)))
        sheet.page.rotation.x = lift * 5
        pose.right[1] += lift * 1.78
        sheet.page.rotation.y = sheet.angle * (1 - t)
      },
    )
    emitCue('paperFileOut')
    yield move(
      'paperFileOut',
      1.16,
      {
        right: [-0.553, desktop + 0.078, 0.078, -0.23, 0.17],
        lean: 0.225,
      },
      0,
      (t, p) => {
        sheet.file(t)
        pose.right[1] = desktop + 0.029 + 0.049 * ease((p - 0.42) * 2.6)
      },
    )
    sheet.dispose()
    emitCue('sigh')
    yield move(
      'exhale',
      0.82,
      {
        right: restRight,
        lean: 0.012,
        turn: 0,
        look: -0.07,
        sigh: 1,
        nod: 0.117,
      },
      0.07,
    )
    yield move('waiting', 0.89, { sigh: 0, nod: 0 })
  }

  let sequence: Generator<Step> | undefined
  let step: Step | undefined
  let time = 0

  function* processWithBreaks(sheet: Sheet, takeBreak: () => Generator<Step> | undefined) {
    for (const action of process(sheet)) {
      yield action
      const pause = takeBreak()
      if (pause) yield* pause
    }
  }

  function update(
    dt: number,
    episode: Generator<Step> | undefined,
    takeBreak: () => Generator<Step> | undefined,
  ) {
    if (episode) {
      sequence = episode
      step = sequence.next().value
    } else if (!sequence) {
      const sheet = papers.take()
      if (!sheet) return
      sequence = processWithBreaks(sheet, takeBreak)
      step = sequence.next().value
    }
    if (!step) return
    time += dt
    const finished = time + 1e-9 >= step.duration
    step.run(finished ? 1 : time / step.duration)
    if (finished || step.until?.()) {
      time = 0
      const next = sequence.next()
      if (next.done) sequence = undefined
      step = next.value
    }
  }

  function draw() {
    desk.drawer.position.z = drawerZ - drawerTravel * pose.drawer
    desk.inkPad.position.set(...pose.pad)
    desk.lid.rotation.x = pose.lid
    desk.stampRoot.position.set(...pose.stamp)
    desk.stampRoot.rotation.set(0, pose.yaw, 0)
    desk.press(pose.depth)
  }

  return { update, draw, pose, move, idle: () => !sequence, phase: () => step?.phase ?? 'idle' }
}
