import * as T from 'three'
import { emitCue } from '../scene/cues'
import { box, cylinder, joint, material, mesh, texture } from '../scene/model'

export const engraving = { width: 1840, height: 232, span: 0.88 }
const metre = engraving.width / engraving.span
export const font = '700 126px Archivo'
const baseline = 160
const wheelWidth = 0.041
const radius = 0.092
const opening = 0.064
const { smoothstep, randFloat } = T.MathUtils

function createWheel(parent: T.Object3D, x: number) {
  const digits = texture(128, 1840, (ctx) => {
    ctx.fillStyle = '#f4f1e6'
    ctx.fillRect(0, 0, 128, 1840)
    ctx.fillStyle = '#17191c'
    ctx.font = '750 158px Archivo'
    ctx.textAlign = 'center'
    for (let i = 0; i < 10; i++) ctx.fillText(String(i), 64, i * 184 + 148)
  })
  const rim = new T.PlaneGeometry(wheelWidth - 0.002, 2 * Math.PI * radius, 1, 80)
  const points = rim.attributes.position
  for (let i = 0; i < points.count; i++) {
    const angle = points.getY(i) / radius
    points.setXYZ(i, points.getX(i), radius * Math.sin(angle), radius * Math.cos(angle))
  }
  rim.computeVertexNormals()
  const wheel = mesh(parent, rim, material(0xffffff, { map: digits }), [x, 0, -radius + 0.004])
  wheel.castShadow = false
  return (digit: number) => {
    wheel.rotation.x = (4.5 - digit) * 0.2 * Math.PI
  }
}

function strainAt(age: number) {
  const creep = 0.16 * smoothstep(age, 0, 0.5) + 0.2 * smoothstep(age, 0.72, 1.3)
  const push = 0.24 * smoothstep(age, 1.45, 2.5)
  const effort = smoothstep(age, 0.5, 2.5)
  const tremble = Math.sin(age * 97) * 0.022 + Math.sin(age * 61) * 0.018
  return creep + push + effort * tremble
}
const release = 2.9
const fall = 0.055

export function createPlate(desk: T.Group, copyright: string) {
  const [before, year = '', after = ''] = copyright.split(/(\d{4})/).map((part) => part.trim())
  const plate = joint(desk, 'copyright plate', [0, 0.565, 0.3655])
  const height = engraving.height / metre
  const gap = 0.014 * metre
  const wheels = year.length * wheelWidth * metre
  const measure = document.createElement('canvas').getContext('2d')!
  measure.font = font
  const widths = [before, after].map((text) => measure.measureText(text).width)
  const start = (engraving.width - widths[0] - widths[1] - wheels - 2 * gap) / 2
  const slot = start + widths[0] + gap
  const end = slot + wheels + gap

  const brass = texture(engraving.width, engraving.height, (ctx) => {
    const sheen = ctx.createLinearGradient(0, 0, engraving.width, engraving.height)
    sheen.addColorStop(0, '#b9a878')
    sheen.addColorStop(0.35, '#dccd9f')
    sheen.addColorStop(0.6, '#c4b382')
    sheen.addColorStop(1, '#a89664')
    ctx.fillStyle = sheen
    ctx.fillRect(0, 0, engraving.width, engraving.height)
    for (let i = 0; i < 2600; i++) {
      ctx.fillStyle = i % 2 ? '#ffffff12' : '#3b2f1012'
      ctx.fillRect(Math.random() * engraving.width - 200, Math.random() * 232, 420, 1)
    }
    ctx.strokeStyle = '#4d4122'
    ctx.lineWidth = 4
    ctx.strokeRect(16, 16, engraving.width - 32, engraving.height - 32)
    ctx.font = font
    for (const [dy, color] of [[3, '#f5ebc8'], [0, '#1d1a12']] as const) {
      ctx.fillStyle = color
      ctx.fillText(before, start, baseline + dy)
      ctx.fillText(after, end, baseline + dy)
    }
  })
  const metal = material(0xffffff, { map: brass, metalness: 0.25, roughness: 0.42 })
  const edge = material(0x8f7f52, { metalness: 0.4, roughness: 0.4 })
  const dark = material(0x111213)
  const left = slot / metre - engraving.span / 2
  const right = left + wheels / metre
  const depth = 0.012
  const surface = joint(plate, 'surface', [0, 0, depth])

  function sheet(x0: number, x1: number, y0: number, y1: number) {
    const part = new T.PlaneGeometry(x1 - x0, y1 - y0)
    const uv = part.attributes.uv
    for (let i = 0; i < uv.count; i++) {
      uv.setXY(
        i,
        (uv.getX(i) ? x1 : x0) / engraving.span + 0.5,
        (uv.getY(i) ? y1 : y0) / height + 0.5,
      )
    }
    mesh(surface, part, metal, [(x0 + x1) / 2, (y0 + y1) / 2, 0])
  }
  const half = engraving.span / 2
  sheet(-half, left, -height / 2, height / 2)
  sheet(right, half, -height / 2, height / 2)
  sheet(left, right, opening / 2, height / 2)
  sheet(left, right, -height / 2, -opening / 2)
  for (const side of [-1, 1]) {
    box(plate, edge, [0, (side * height) / 2, depth / 2], [engraving.span, 0.002, depth])
    box(plate, edge, [side * half, 0, depth / 2], [0.002, height, depth])
    const screw = cylinder(surface, edge, [side * (half - 0.026), 0, 0.001], 0.008, 0.004)
    screw.rotation.x = Math.PI / 2
    box(surface, dark, [side * (half - 0.026), 0, 0.0034], [0.012, 0.002, 0.001]).rotation.z = 0.6
  }
  const digits = [...year].map((digit, i) => {
    const turn = createWheel(plate, left + (i + 0.5) * wheelWidth)
    turn(Number(digit))
    return { turn, value: Number(digit) }
  })
  const units = digits.at(-1)
  for (let i = 0; i <= year.length; i++) {
    box(plate, dark, [left + i * wheelWidth, 0, 0.006], [0.0022, opening, 0.007])
  }

  let next = randFloat(3.2, 4.4)
  let age = -Infinity
  let snapped = false
  return {
    surface,
    layout: { left: start, year: slot, right: end, before, middle: year, after },
    glance: () => smoothstep(age, 0.55, 0.68) - smoothstep(age, 1.75, 1.9),
    update(dt: number) {
      next -= dt
      age += dt
      if (next <= 0) {
        next = randFloat(15, 28)
        age = 0
        snapped = false
        emitCue('frameNudge')
      }
      if (!snapped && age >= release + fall) {
        snapped = true
        emitCue('clockSnapBack')
      }
    },
    draw(reduced: boolean) {
      if (!units) return
      const since = age - release - fall
      let strain = strainAt(age)
      if (reduced || age < 0) strain = 0
      else if (since >= 0) strain = -0.24 * Math.sin(since * 38) * Math.exp(-since * 9)
      else if (age > release) strain = strainAt(release) * (1 - (age - release) / fall)
      units.turn(units.value + strain)
      const kick = since >= 0 && !reduced ? Math.sin(since * 52) * Math.exp(-since * 13) : 0
      plate.position.y = 0.565 - 0.0045 * kick
      plate.rotation.z = 0.006 * kick
    },
  }
}
