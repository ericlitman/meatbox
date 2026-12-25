import * as T from 'three'
import { emitCue } from './cues'
import { desktop, ink } from './desk'
import { randomVerdict } from './ink'
import { box, material, mesh, texture } from './model'

const width = 0.304
const length = 0.392
const rows = 48
const columns = 8
const slot = 0.319
const pitch = 0.0095
export const pageY = desktop + 0.0012
export const workZ = -0.017
export const skew = -0.082
export const overflowThreshold = 7

export function form(serial: number) {
  return texture(608, 784, (ctx) => {
    ctx.fillStyle = '#faf8f2'
    ctx.fillRect(0, 0, 608, 784)
    ctx.fillStyle = '#c5c9ca'
    ctx.fillRect(30, 32, 548, 69)
    ctx.fillStyle = '#575c60'
    ctx.font = '800 26px Archivo'
    ctx.fillText('AGENT DECISION', 47, 76)
    ctx.font = '600 18px monospace'
    ctx.fillText('MB-81 / ' + String(serial).padStart(5, '0'), 413, 74)
    ctx.strokeStyle = '#9aa2a3'
    ctx.lineWidth = 2
    ctx.strokeRect(31, 122, 546, 80)
    ctx.fillStyle = '#989fa1'
    ctx.fillRect(306, 122, 2, 80)
    for (const x of [45, 322]) {
      ctx.fillRect(x, 138, 103, 8)
      ctx.fillRect(x, 172, 227, 3)
    }
    for (let i = 0; i < 17; i++) {
      const y = 230 + i * 21 + (i > 5 ? 92 : 0)
      ctx.fillStyle = i % 6 ? '#b3b6b6' : '#868e91'
      const end = i % 6 === 5 ? 303 : 566
      for (let x = 34; x < end;) {
        const size = 12 + 54 * Math.random()
        ctx.fillRect(x, y, Math.min(size, end - x), 6)
        x += size + 8
      }
    }
    ctx.strokeRect(178, 350, 252, 92)
    ctx.strokeRect(351, 692, 225, 55)
    ctx.fillStyle = '#81878a'
    ctx.fillRect(32, 731, 270, 2)
    ctx.font = '600 12px Archivo'
    ctx.fillText('AUTHORIZED HUMAN', 34, 748)
    for (let x = 366; x < 556; x += 3 + Math.floor(Math.random() * 7)) {
      ctx.fillRect(x, 701, 1 + Math.random() * 4, 36)
    }
  })
}

const edge = material(0xbbb8ae)

function sheet(parent: T.Group, serial: number, stack: number) {
  const map = form(serial)
  map.center.set(0.5, 0.5)
  map.rotation = Math.PI
  const surface = material(0xffffff, { map, side: T.DoubleSide, shadowSide: T.BackSide })
  const geometry = new T.PlaneGeometry(width, length, columns, rows)
  const page = mesh(parent, geometry, surface, [0.64, desktop, slot])
  const vertices = geometry.attributes.position
  const thickness = box(page, edge, [0, -pitch / 2, 0], [width, pitch * 0.86, length])
  thickness.visible = false
  let yaw = T.MathUtils.randFloatSpread(0.26)
  let x = 0.61 + T.MathUtils.randFloatSpread(0.046)
  let z = 0.035 + T.MathUtils.randFloatSpread(0.038)
  const y = pageY + stack * pitch
  const angle = T.MathUtils.randFloatSpread(0.052)

  function bend(path: (distance: number) => [number, number], twist = 0) {
    for (let row = 0; row <= rows; row++) {
      const t = 1 - row / rows
      const [height, depth] = path(t * length)
      for (let col = 0; col <= columns; col++) {
        const across = width * (col / columns - 0.5)
        vertices.setXYZ(
          row * (columns + 1) + col,
          across,
          height + across * t * twist * Math.min(1, height * 24),
          depth,
        )
      }
    }
    vertices.needsUpdate = true
    geometry.computeVertexNormals()
    geometry.computeBoundingSphere()
  }

  function feed(t: number) {
    const roll = T.MathUtils.smoothstep(t, 0, 0.72)
    const flop = T.MathUtils.smootherstep(t, 0.54, 0.96)
    const settle = T.MathUtils.smoothstep(t, 0.69, 0.94)
    page.position.set(
      T.MathUtils.lerp(0.64, x, settle),
      T.MathUtils.lerp(desktop, y, settle),
      T.MathUtils.lerp(slot, z + length / 2, settle),
    )
    page.rotation.y = yaw * settle
    const radius = 0.208
    const tilt = (Math.PI / 2) * (1 - flop)
    const arc = tilt * radius
    const flutter = Math.sin(roll * Math.PI) * 0.075
    bend((s) => {
      const visible = Math.max(0, s - length * (1 - roll))
      const a = Math.min(arc, visible) / radius
      const tail = Math.max(0, visible - arc)
      const height = radius * (Math.cos(tilt - a) - Math.cos(tilt))
      const depth = radius * (Math.sin(tilt) - Math.sin(tilt - a)) + tail
      const spring = Math.sin(Math.PI * T.MathUtils.smoothstep(t, 0.96, 1)) * 0.007
      return [height + (spring * s) / length, -depth]
    }, flutter)
    if (t === 1) {
      thickness.visible = stack > 0
      page.position.set(x, y, z)
      bend((s) => [0, length / 2 - s])
    }
  }

  function jostle(dx: number, dz: number, turn: number) {
    x = T.MathUtils.clamp(x + dx, 0.56, 0.665)
    z = T.MathUtils.clamp(z + dz, -0.01, 0.075)
    yaw = T.MathUtils.clamp(yaw + turn, -0.24, 0.24)
    page.position.set(x, y, z)
    page.rotation.y = yaw
  }

  function slide(t: number) {
    const drop = T.MathUtils.smoothstep(t, 0.56, 0.9)
    thickness.scale.y = 1 - drop
    thickness.position.y = (-pitch * thickness.scale.y) / 2
    if (drop === 1) thickness.visible = false
    page.position.set(x * (1 - t), T.MathUtils.lerp(y, pageY, drop), T.MathUtils.lerp(z, workZ, t))
    page.rotation.y = T.MathUtils.lerp(yaw, angle, t)
  }

  function file(t: number) {
    page.position.set(-0.64, pageY, slot)
    const radius = 0.026
    const turn = (radius * Math.PI) / 2
    bend((s) => {
      const d = s - (length + turn) * t + turn
      const rise = 0.041 * T.MathUtils.smoothstep(t, 0, 0.19)
      const bendRadius = radius + rise
      const over = d - (bendRadius * Math.PI) / 2
      if (over >= 0) return [0.003 + rise * Math.exp(-90 * over * over), -bendRadius - over]
      const a = Math.max(0, d / bendRadius)
      return [0.003 - radius + bendRadius * Math.sin(a), bendRadius * (Math.cos(a) - 1)]
    })
  }

  function imprint() {
    const ctx = map.image.getContext('2d')!
    ctx.translate(304, 392)
    ctx.rotate(angle - skew)
    ctx.fillStyle = ctx.strokeStyle = ink
    ctx.globalAlpha = 0.28
    ctx.fillRect(-117, -44, 234, 88)
    ctx.globalAlpha = 1
    ctx.lineWidth = 17
    ctx.strokeRect(-117, -44, 234, 88)
    ctx.font = '900 72px Archivo'
    ctx.textAlign = 'center'
    ctx.fillText(randomVerdict(), 0, 25, 211)
    ctx.fillStyle = '#faf8f2aa'
    for (let i = 0; i < 720; i++) {
      ctx.fillRect(Math.random() * 216 - 108, Math.random() * 84 - 42, 1.4, 1.4)
    }
    map.needsUpdate = true
  }

  function dispose() {
    page.removeFromParent()
    thickness.geometry.dispose()
    geometry.dispose()
    surface.dispose()
    map.dispose()
  }

  return {
    page,
    feed,
    jostle,
    slide,
    file,
    imprint,
    dispose,
    get x() {
      return x
    },
    y,
    get z() {
      return z
    },
    angle,
  }
}

export type Sheet = ReturnType<typeof sheet>

export function createPaperFeed(desk: T.Group) {
  const stack: Sheet[] = []
  let incoming: Sheet | undefined
  let serial = 0
  let feedTime = 0
  let pending = 0
  let rapid = 0
  let duration = 1.46
  let next = 0.8
  let collecting = false

  function update(dt: number, schedule = true) {
    if (schedule) next -= dt
    if (next < 1e-9) {
      pending++
      next = Math.random() < 0.14 ? T.MathUtils.randFloat(4.5, 8.5) : T.MathUtils.randFloat(16, 25)
    }
    if (!incoming && pending && !collecting) {
      pending--
      duration = rapid ? 0.64 : 1.46
      if (rapid) rapid--
      incoming = sheet(desk, ++serial, stack.length)
      feedTime = 0
      emitCue('paperFeedStart')
    }
    if (!incoming) return
    feedTime = Math.min(1, feedTime + dt / duration)
    incoming.feed(feedTime)
    if (feedTime === 1) {
      stack.push(incoming)
      incoming = undefined
      emitCue('paperFlop')
    }
  }

  return {
    update,
    serial: () => serial,
    roomForBurst: () => stack.length + pending + Number(!!incoming) < overflowThreshold,
    burst(count: number) {
      rapid += count
      pending += count
      update(0, false)
    },
    jostle(dx: number, dz: number, turn: number) {
      stack.forEach((sheet, i) => {
        const loose = (i + 1) / stack.length
        sheet.jostle(dx * loose, dz * loose, turn * loose * (i % 2 ? -1 : 1))
      })
    },
    holdFeed() {
      collecting = true
    },
    scoop() {
      return stack.splice(1)
    },
    take(when: 'firstAvailable' | 'queueFinished' = 'queueFinished') {
      if (incoming || (when === 'queueFinished' && pending)) return
      const top = stack.pop()
      collecting = !!top
      return top
    },
    release() {
      collecting = false
    },
    spawnPapers(count: number) {
      if (Number.isSafeInteger(count) && count > 0) pending += count
    },
    state: () => ({
      queueCount: pending + stack.length + Number(!!incoming),
      stackCount: stack.length,
    }),
  }
}
