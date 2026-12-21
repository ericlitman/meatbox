import * as T from 'three'
import { emitCue } from './cues'
import { box, cylinder, joint, material, oval } from './model'

type Status = 'on' | 'flickering' | 'out' | 'restoring'
const tile = 21.6 / 28
const x = 0.3 - 3 * tile
const z = -0.15 - 1.5 * tile
const offset = 0.185
export const socket = new T.Vector3(x, 2.841, z + offset)
const metal = material(0x929997, { metalness: 0.46, roughness: 0.34 })

export function createTube(parent: T.Group, color: number) {
  const tube = joint(parent, 'T8')
  const glass = material(color, { emissive: 0xeaffff, emissiveIntensity: 0 })
  cylinder(tube, glass, [0, 0, 0], 0.019, 1.24).rotation.z = Math.PI / 2
  for (const side of [-1, 1]) {
    cylinder(tube, metal, [side * 0.64, 0, 0], 0.021, 0.04).rotation.z = Math.PI / 2
    for (const y of [-0.006, 0.006]) {
      cylinder(tube, metal, [side * 0.666, y, 0], 0.002, 0.012).rotation.z = Math.PI / 2
    }
  }
  return { tube, glass }
}

export function createFluorescent(room: T.Group) {
  const frame = joint(room, 'troffer', [x, 2.9, z])
  const reflector = material(0x999f9d, { emissive: 0xdaf3ff })
  box(frame, reflector, [0, -0.01, 0], [tile * 2, 0.02, tile])
  for (const side of [-1, 1]) {
    box(frame, metal, [side * (tile - 0.022), -0.03, 0], [0.044, 0.06, tile])
    box(frame, metal, [0, -0.025, side * (tile / 2 - 0.014)], [tile * 2, 0.05, 0.028])
    for (const dz of [-offset, offset]) {
      box(frame, metal, [side * 0.686, -0.048, dz], [0.048, 0.06, 0.052], 0.008)
    }
  }
  const fixed = createTube(frame, 0xe3ebed)
  fixed.tube.position.set(0, -0.059, -offset)
  const removable = createTube(room, 0xe3ebed)
  removable.tube.position.copy(socket)
  const arc = oval(
    frame,
    new T.MeshBasicMaterial({ color: 0xffffff }),
    [-0.644, -0.069, offset],
    [0.073, 0.051, 0.052],
  )
  const light = new T.PointLight(0xf6fbff, 1.4, 5, 1.6)
  light.position.set(x, 2.76, z)
  room.add(light)

  let status: Status = 'on'
  let age = 0
  let next = T.MathUtils.randFloat(95, 150)
  let pulse = 0
  let power = 1
  let callDue = false
  let arrival: number | undefined
  let repairing = false

  function triggerBulbOutage() {
    if (status !== 'on' || repairing) return
    status = 'flickering'
    age = pulse = 0
  }

  function update(dt: number, available: boolean) {
    age += dt
    if (status === 'on' && !repairing) {
      next -= dt
      if (next <= 0 && available) triggerBulbOutage()
    }
    if (status === 'flickering') {
      if (age >= 2.48) {
        emitCue('bulbPop')
        status = 'out'
        age = power = 0
        callDue = true
      } else if (age >= pulse) {
        power = power > 0.7 ? Math.random() * 0.58 : 0.8 + Math.random() * 0.4
        pulse = age + T.MathUtils.randFloat(0.055, 0.25)
        if (power < 0.7) emitCue('bulbFlicker')
      }
    } else if (status === 'restoring') {
      if (age >= 0.64) {
        power = 1
        status = 'on'
        next = T.MathUtils.randFloat(95, 150)
        emitCue('bulbRestore')
      } else {
        const lit = age < 0.09 || (age >= 0.29 && age < 0.43)
        if (lit && !power) emitCue('bulbFlicker')
        power = lit ? 0.93 : 0
      }
    }
    if (arrival !== undefined) arrival -= dt
  }

  function draw(dip: number) {
    arc.visible = status === 'out' && age < 0.085
    const level = arc.visible ? 1.65 : power * (1 - dip)
    light.intensity = 1.4 * level
    fixed.glass.emissiveIntensity = 2.1 * (1 - dip)
    reflector.emissiveIntensity = 0.24 + 0.64 * level
    removable.glass.color.setHex(status === 'out' ? 0x565957 : 0xe3ebed)
    removable.glass.emissiveIntensity = 3.2 * level
    if (status === 'on') return 1
    return status === 'flickering' ? 0.8 + 0.2 * level : level
  }

  return {
    update,
    draw,
    triggerBulbOutage,
    getBulbState: () => ({
      status,
      repairPending: arrival !== undefined || (repairing && status !== 'on'),
    }),
    needsCall: () => callDue,
    reserved: () => status !== 'on' || repairing,
    due: () => arrival !== undefined && arrival <= 0,
    press() {
      if (!callDue) return
      callDue = false
      arrival = 15
      emitCue('deskButtonPress')
    },
    dispatch() {
      repairing = true
      callDue = false
      arrival = undefined
      status = 'out'
      age = 1
      power = 0
    },
    remove() {
      removable.tube.visible = false
      emitCue('bulbRemove')
    },
    install() {
      removable.tube.visible = true
      status = 'restoring'
      age = 0
      emitCue('bulbInstall')
    },
    leave() {
      repairing = false
    },
  }
}

export type Fluorescent = ReturnType<typeof createFluorescent>
