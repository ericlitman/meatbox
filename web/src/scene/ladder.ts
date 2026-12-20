import * as T from 'three'
import { box, contact, cylinder, joint, material } from './model'

const length = 1.31
const spread = 0.35
const railGap = 0.033
const pitch = 0.229
export const rise = pitch * Math.cos(spread)
export const run = pitch * Math.sin(spread)
export const depth = length * Math.sin(spread) + railGap

export function createLadder(parent: T.Group) {
  const hinge = joint(parent, 'ladder')
  const steel = material(0xbec5c3, { metalness: 0.38, roughness: 0.36 })
  const rubber = material(0x25292b)
  const paint = material(0xb35b24)
  const cap = box(hinge, paint, [0, 0, 0], [0.55, 0.068, 0.202], 0.014)
  box(cap, rubber, [0, 0.035, 0], [0.43, 0.006, 0.14])
  const rails = [-1, 1].map((side) => {
    const legs = joint(hinge, 'rails', [0, 0, side * railGap])
    const feet = [-1, 1].map((flank) => {
      const x = flank * 0.235
      box(legs, steel, [x, -length / 2, 0], [0.04, length, 0.055], 0.004)
      box(legs, rubber, [x, 0.032 - length, 0], [0.051, 0.066, 0.066], 0.005)
      box(legs, paint, [x, -0.232, side * 0.029], [0.036, 0.121, 0.004])
      return contact(parent, [0, 0.002, 0], 0.24, 0.23, 0.6)
    })
    const rungs = []
    for (let i = 1; i <= 4; i++) {
      if (side > 0 && i % 2) continue
      const rung = joint(legs, 'rung', [0, i * pitch - length, 0])
      box(rung, steel, [0, -0.018, side * 0.035], [0.45, 0.035, side < 0 ? 0.121 : 0.032])
      if (side < 0) box(rung, rubber, [0, 0, -0.036], [0.42, 0.004, 0.084])
      rungs.push(rung)
    }
    return { side, legs, rungs, feet }
  })
  const braces = [-1, 1].map((side) => {
    const pivot = joint(hinge, 'spreader', [side * 0.268, 0, 0])
    cylinder(pivot, rubber, [0, 0, 0], 0.021, 0.021).rotation.z = Math.PI / 2
    const links = [-1, 1].map((sign) => {
      const link = joint(pivot, 'link')
      box(link, steel, [0, 0, sign * 0.132], [0.012, 0.025, 0.264])
      return { link, sign }
    })
    return { pivot, links }
  })

  function open(t: number, floor: number) {
    const angle = spread * t
    hinge.position.y = floor + length * Math.cos(angle)
    for (const { side, legs, rungs, feet } of rails) {
      legs.rotation.x = -side * angle
      for (const rung of rungs) rung.rotation.x = side * angle
      legs.updateWorldMatrix(true, false)
      feet.forEach((foot, i) => {
        foot.position.set(i ? 0.235 : -0.235, -length, 0).applyMatrix4(legs.matrixWorld)
        foot.position.y = 0.002
        foot.material.opacity = 0.6 * Math.exp(-18 * floor)
      })
    }
    const fold = Math.acos((railGap + 0.67 * Math.sin(angle)) / 0.264)
    for (const { pivot, links } of braces) {
      pivot.position.y = -0.67 * Math.cos(angle) + 0.264 * Math.sin(fold)
      for (const { link, sign } of links) link.rotation.x = sign * fold
    }
  }
  return { hinge, open }
}
