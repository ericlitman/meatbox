import * as T from 'three'
import { box, contact, cylinder, joint, material, mesh } from '../scene/model'
import { exitFace } from '../scene/room'
import { createPendulum } from './pendulum'

export const face = { width: 256, height: 96, span: 0.6 }
const drop = 0.4

export function createExitSign(scene: T.Scene) {
  const hanger = joint(scene, 'hanging exit sign', [0, 0, 0])
  hanger.rotation.order = 'YXZ'
  hanger.rotation.y = 0.36
  const jamb = material(0x515953)
  const steel = material(0x959b99, { metalness: 0.39 })
  const height = (face.span * face.height) / face.width
  const middle = -drop - height / 2
  for (const side of [-1, 1]) {
    cylinder(hanger, steel, [side * 0.2, -drop / 2, 0], 0.006, drop)
    cylinder(hanger, steel, [side * 0.2, -0.008, 0], 0.028, 0.016)
  }
  box(hanger, jamb, [0, middle, 0], [face.span + 0.034, height + 0.034, 0.09], 0.006)
  const front = exitFace()
  const placard = mesh(hanger, new T.PlaneGeometry(face.span, height), front, [0, middle, 0.0465])
  placard.castShadow = placard.receiveShadow = false
  const glow = new T.PointLight(0xff5a3c, 0, 2.6, 1.7)
  glow.position.set(0, middle, 0.3)
  hanger.add(glow)
  const shade = contact(scene, [0, 0, 0], 0.9, 0.4, 0.3)
  shade.rotation.x = Math.PI / 2
  const sideways = createPendulum(0.34, 0.9, -1.2, 1.2)
  const forward = createPendulum(0.34, 1.3, -1.2, 1.2)
  let lit = false
  let age = Infinity
  return {
    placard,
    hang(x: number, z: number) {
      hanger.position.set(x, 2.9, z)
      shade.position.set(x, 2.899, z)
    },
    light(on: boolean) {
      if (on !== lit) age = 0
      lit = on
    },
    update(dt: number, ax: number, az: number) {
      age += dt
      sideways.update(dt, ax)
      forward.update(dt, az)
    },
    draw(reduced: boolean) {
      const struck = reduced || age > 0.21 || age < 0.05 || (age > 0.1 && age < 0.14)
      const power = lit && struck ? 1 : 0
      front.color.setScalar(0.8 + 1.5 * power)
      glow.intensity = 2.4 * power
      hanger.rotation.z = sideways.angle()
      hanger.rotation.x = -forward.angle()
    },
  }
}
