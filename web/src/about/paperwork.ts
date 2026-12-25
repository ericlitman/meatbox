import * as T from 'three'
import { desktop } from '../scene/desk'
import { impression } from '../scene/ink'
import { box, contact, joint, material, mesh, texture } from '../scene/model'
import { createPendulum } from './pendulum'

export const page = { width: 608, height: 784, span: 0.37 }
export const nameLine = { left: 44, top: 112, size: 124 }
export const versionLine = { left: 46, top: 268, size: 72 }

function print(name: string, version: string, build: string) {
  return texture(page.width, page.height, (ctx) => {
    ctx.fillStyle = '#faf8f2'
    ctx.fillRect(0, 0, page.width, page.height)
    ctx.fillStyle = '#c5c9ca'
    ctx.fillRect(30, 32, 548, 54)
    ctx.fillStyle = '#575c60'
    ctx.font = '800 26px Archivo'
    ctx.fillText('AGENT DECISION', 47, 68)
    ctx.font = '600 18px monospace'
    ctx.textAlign = 'right'
    ctx.fillText('MB-81 / ' + build.padStart(5, '0'), 564, 66)
    ctx.textAlign = 'left'
    ctx.strokeStyle = '#9aa2a3'
    ctx.lineWidth = 3
    ctx.strokeRect(31, 102, 546, 148)
    ctx.strokeRect(31, 250, 546, 106)
    ctx.fillStyle = '#17191c'
    for (const [text, { left, top, size }, weight] of [
      [name, nameLine, 850],
      [version, versionLine, 700],
    ] as const) {
      ctx.font = `${weight} ${size}px Archivo`
      ctx.textBaseline = 'middle'
      ctx.fillText(text, left, top + size / 2, page.width - 2 * left)
    }
    ctx.textBaseline = 'alphabetic'
    for (let i = 0; i < 14; i++) {
      const y = 386 + i * 21
      ctx.fillStyle = i % 5 ? '#b3b6b6' : '#868e91'
      const end = i % 5 === 4 ? 303 : 566
      for (let x = 34; x < end;) {
        const size = 12 + 54 * Math.random()
        ctx.fillRect(x, y, Math.min(size, end - x), 6)
        x += size + 8
      }
    }
    ctx.strokeRect(351, 692, 225, 55)
    ctx.fillStyle = '#81878a'
    ctx.fillRect(32, 731, 270, 2)
    ctx.font = '600 12px Archivo'
    ctx.fillText('AUTHORIZED HUMAN', 34, 748)
    for (let x = 366; x < 556; x += 3 + Math.floor(Math.random() * 7)) {
      ctx.fillRect(x, 701, 1 + Math.random() * 4, 36)
    }
    ctx.translate(424, 470)
    ctx.rotate(-0.13)
    ctx.globalAlpha = 0.9
    ctx.drawImage(impression('FINE').image, -140, -52, 280, 105)
  })
}

export function createPaperwork(desk: T.Group, name: string, version: string, build: string) {
  const x = 0.665
  const length = (page.span * page.height) / page.width
  const fold = 0.008
  const paper = { side: T.DoubleSide, shadowSide: T.BackSide } as const
  const blank = material(0xfaf8f2, paper)
  const hinge = joint(desk, 'app form', [x, desktop + 0.001 - fold, 0.438])
  const flap = mesh(desk, new T.PlaneGeometry(page.span, 0.062), blank, [
    x,
    desktop + 0.0015,
    0.407,
  ])
  flap.rotation.x = -Math.PI / 2
  const bend = new T.CylinderGeometry(fold, fold, page.span, 8, 1, true, 0, Math.PI / 2)
  mesh(hinge, bend, blank, [0, 0, 0]).rotation.set(0, 0, Math.PI / 2)
  const sheet = new T.PlaneGeometry(page.span, length, 1, 24)
  const points = sheet.attributes.position
  for (let i = 0; i < points.count; i++) {
    points.setZ(i, 0.022 * (0.5 - points.getY(i) / length) ** 3)
  }
  sheet.computeVertexNormals()
  const front = mesh(
    hinge,
    sheet,
    material(0xffffff, { ...paper, map: print(name, version, build) }),
    [0, -length / 2, fold],
  )
  const tape = material(0xd8c795, { transparent: true, opacity: 0.86 })
  for (const side of [-1, 1]) {
    const strip = box(desk, tape, [x + side * 0.135, desktop + 0.0025, 0.387], [0.046, 0.001, 0.07])
    strip.rotation.y = side * 0.14
  }
  contact(desk, [x + 0.006, desktop - 0.25, 0.3955], 0.56, 0.68, 0.34).rotation.x = 0
  const flutter = createPendulum(0.2, 2.4, 0, 1.2)
  return {
    front,
    update: flutter.update,
    draw() {
      hinge.rotation.x = -flutter.angle()
    },
  }
}
