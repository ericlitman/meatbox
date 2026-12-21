import * as T from 'three'
import { createVerdicts, impression } from './ink'
import { box, contact, curve, cylinder, joint, material, mesh } from './model'
import { form } from './paper'

const steel = material(0x929d9e, { metalness: 0.48, roughness: 0.34 })
const enamel = material(0x59686b)
const rubber = material(0x252a2d)
const paper = material(0xf9f8f1)
const edges = material(0xcacac4)
export const thickness = 0.134
const verdict = createVerdicts()

export function ream(parent: T.Group, approved: boolean, height = thickness) {
  const stack = joint(parent, approved ? 'approved' : 'fresh')
  box(stack, edges, [0, height / 2, 0], [0.292, height, 0.381])
  const layers = Math.round(height / 0.016)
  for (let i = 0; i < layers; i++) {
    const h = height / layers
    box(stack, paper, [0, (i + 0.5) * h, 0], [0.304, h - 0.0018, 0.392]).rotation.y = approved
      ? 0.015 * Math.sin(i * 7)
      : 0
  }
  const page = material(0xffffff, { map: form(approved ? 496 : 781) })
  mesh(stack, new T.PlaneGeometry(0.304, 0.392), page, [0, height + 0.0003, 0]).rotation.x =
    -Math.PI / 2
  const red = approved ? material(0xffffff, { alphaTest: 0.35 }) : null
  if (red) {
    mesh(stack, new T.PlaneGeometry(0.184, 0.071), red, [0, height + 0.0008, 0]).rotation.set(
      -Math.PI / 2,
      0,
      0.132,
    )
  }
  function stamp() {
    if (!red) return
    red.map?.dispose()
    red.map = impression(verdict())
  }
  return { stack, stamp }
}

export function createCart(group: T.Group) {
  const cart = joint(group, 'cart')
  const wheels: T.Group[] = []
  for (const side of [-1, 1]) {
    const x = side * 0.229
    curve(
      cart,
      steel,
      [
        [x, 0.19, -0.39],
        [x, 0.716, -0.41],
        [x, 1, -0.54],
      ],
      0.018,
    )
    cylinder(cart, steel, [x, 0.513, 0.406], 0.017, 0.672)
    box(cart, enamel, [x, 0.217, 0], [0.041, 0.057, 0.86], 0.007)
    for (const end of [-1, 1]) {
      const z = end * 0.356
      const fork = joint(cart, 'caster', [x, 0, z])
      cylinder(fork, steel, [0, 0.163, 0], 0.024, 0.084)
      for (const sign of [-1, 1]) {
        box(fork, steel, [sign * 0.029, 0.098, 0], [0.009, 0.081, 0.039], 0.004)
      }
      const wheel = joint(fork, 'wheel', [0, 0.067, 0])
      cylinder(wheel, rubber, [0, 0, 0], 0.067, 0.048).rotation.z = Math.PI / 2
      cylinder(wheel, steel, [0, 0, 0], 0.041, 0.052).rotation.z = Math.PI / 2
      cylinder(wheel, enamel, [0, 0.023, 0], 0.009, 0.053).rotation.z = Math.PI / 2
      contact(fork, [0, 0.003, 0], 0.21, 0.32, 0.77)
      wheels.push(wheel)
    }
  }
  const handle = joint(cart, 'pushBar', [0, 1, -0.54])
  cylinder(handle, rubber, [0, 0, 0], 0.023, 0.482).rotation.z = Math.PI / 2
  box(cart, enamel, [0, 0.226, 0], [0.439, 0.027, 0.817], 0.008)
  contact(cart, [0, 0.001, 0], 0.94, 1.34, 0.46)
  function basket(side: number, height: number) {
    const bin = joint(cart, 'basket', [0, height, side * 0.205])
    box(bin, enamel, [0, -0.022, 0], [0.47, 0.043, 0.401], 0.006)
    for (const sign of [-1, 1]) {
      const z = sign * 0.194
      const x = sign * 0.223
      box(bin, steel, [x, 0.146, 0], [0.021, 0.024, 0.402], 0.006)
      box(bin, steel, [0, 0.146, z], [0.451, 0.024, 0.021], 0.006)
      box(bin, steel, [0, 0.068, z], [0.451, 0.009, 0.009])
      for (let i = -2; i <= 2; i++) {
        cylinder(bin, steel, [x, 0.07, i * 0.085], 0.006, 0.14)
        cylinder(bin, steel, [i * 0.104, 0.07, z], 0.006, 0.14)
      }
    }
    const base = side > 0 ? 0.173 : 0.109
    const pile = joint(bin, 'pile')
    pile.rotation.y = Math.PI / 2
    const { stamp } = ream(pile, side < 0, base)
    return { top: joint(pile, 'top', [0, base, 0]), stamp }
  }
  const fresh = basket(1, 0.704)
  const approved = basket(-1, 0.628)
  return {
    cart, handle, wheels,
    fresh: fresh.top,
    approved: approved.top,
    stampCart: approved.stamp,
  }
}
