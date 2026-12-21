import * as T from 'three'
import { foldedSheet } from './basket'
import { box, contact, cylinder, joint, material, mesh, sculpt } from './model'

const { PI, sin, cos } = Math

function dolly(bin: T.Group) {
  const rubber = material(0x1b1c1e)
  const steel = material(0x9a9b95, { metalness: 0.45 })
  cylinder(bin, rubber, [0, 0.107, 0], 0.253, 0.056, 0.266)
  contact(bin, [0, 0.002, 0], 0.89, 0.78, 0.84)
  return Array.from({ length: 5 }, (_, i) => {
    const a = (2 * PI * i) / 5
    const fork = joint(bin, 'caster', [0.212 * sin(a), 0, 0.212 * cos(a)])
    cylinder(fork, steel, [0, 0.078, 0], 0.026, 0.032)
    const wheel = joint(fork, 'wheel', [0, 0.039, -0.021])
    cylinder(wheel, rubber, [0, 0, 0], 0.039, 0.04).rotation.z = PI / 2
    cylinder(wheel, steel, [0, 0, 0], 0.018, 0.043).rotation.z = PI / 2
    for (const side of [-1, 1]) {
      box(fork, steel, [side * 0.025, 0.058, -0.01], [0.006, 0.052, 0.022]).rotation.x = 0.49
      box(wheel, rubber, [side * 0.022, 0.012, 0], [0.002, 0.006, 0.006])
    }
    contact(fork, [0, 0.003, -0.02], 0.117, 0.137, 0.76)
    return wheel
  })
}

function liner(bin: T.Group) {
  const plastic = material(0x252629, { side: T.DoubleSide, roughness: 0.43 })
  const folds = sculpt(bin, plastic, [
    [0.815, 0.316, 0.316],
    [0.843, 0.315, 0.315],
    [0.878, 0.309, 0.309],
    [0.897, 0.318, 0.318],
    [0.917, 0.314, 0.314],
    [0.922, 0.29, 0.29],
    [0.898, 0.281, 0.281],
    [0.57, 0.253, 0.253],
    [0.568, 0, 0],
  ])
  const points = folds.geometry.attributes.position
  for (let i = 0; i < points.count; i++) {
    const y = points.getY(i)
    const drape = 0.5 + 7 * Math.abs(y - 0.92)
    const r = 1 + drape * (0.018 * sin(i * 2.2) + T.MathUtils.randFloatSpread(0.031))
    points.setXYZ(i, points.getX(i) * r, y + drape * 0.013 * cos(i), points.getZ(i) * r)
  }
  folds.geometry.computeVertexNormals()
}

export function createBarrel(group: T.Group) {
  const bin = joint(group, 'rolling trash barrel')
  const wheels = dolly(bin)
  const gray = material(0x787d80, { roughness: 0.89 })
  sculpt(bin, gray, [
    [0.123, 0.226, 0.226],
    [0.149, 0.239, 0.239],
    [0.689, 0.282, 0.282],
    [0.702, 0.296, 0.296],
    [0.727, 0.296, 0.296],
    [0.736, 0.287, 0.287],
    [0.896, 0.303, 0.303],
  ])
  for (let i = 0; i < 16; i++) {
    const rib = joint(bin, 'molded rib')
    rib.rotation.y = (PI * i) / 8
    box(rib, gray, [0, 0.432, 0.261], [0.041, 0.509, 0.019], 0.009).rotation.x = 0.08
  }
  for (const side of [-1, 1]) {
    const handle = joint(bin, 'molded handle', [side * 0.349, 0.826, 0])
    box(handle, gray, [0, 0, 0], [0.042, 0.044, 0.211], 0.013)
    for (const end of [-1, 1]) {
      box(handle, gray, [-side * 0.039, -0.03, end * 0.089], [0.118, 0.05, 0.032], 0.011)
        .rotation.z = side * 0.59
    }
  }
  liner(bin)
  const trash = joint(bin, 'discarded forms')
  const paper = material(0xf1eee5, { side: T.DoubleSide, flatShading: true })
  for (let i = 0; i < 13; i++) {
    const a = 2.4 * i
    const r = 0.164 * Math.sqrt(i / 12)
    const sheet = mesh(trash, foldedSheet(), paper, [r * sin(a), 0.705, r * cos(a)])
    sheet.rotation.set(0.54 * sin(a), a, 0.53 * cos(a))
  }
  return { bin, wheels, trash }
}
