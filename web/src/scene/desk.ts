import * as T from 'three'
import { box, contact, cylinder, joint, material, mesh, oval, texture, type Point } from './model'

export const ink = '#bc0828'
export const desktop = 0.78
export const stampHome: Point = [-0.54, desktop, -0.355]
export const drawerZ = -0.414
export const padHeight = 0.023
export const compression = 0.048

function createStamp(parent: T.Group) {
  const steel = material(0x5b6063, { metalness: 0.38, roughness: 0.38 })
  const rubber = material(0x1a181b)
  const enamel = material(0x26282b, { roughness: 0.36 })
  const stampRoot = joint(parent, 'stampRoot', stampHome)
  const plunger = joint(stampRoot, 'plunger', [0, 0.123, 0])
  const flipCarriage = joint(stampRoot, 'flipCarriage', [0, 0.061, 0])
  const die = material(ink)
  for (const side of [-1, 1]) {
    box(stampRoot, steel, [0, 0.004, side * 0.037], [0.16, 0.008, 0.009], 0.002)
    box(stampRoot, steel, [side * 0.07, 0.004, 0], [0.019, 0.008, 0.071], 0.002)
    for (const end of [-1, 1]) {
      box(stampRoot, steel, [side * 0.065, 0.034, end * 0.023], [0.011, 0.059, 0.026], 0.003)
    }
    box(plunger, enamel, [side * 0.076, -0.0295, 0], [0.011, 0.071, 0.068], 0.003)
    cylinder(flipCarriage, steel, [side * 0.07, 0, 0], 0.006, 0.029).rotation.z = Math.PI / 2
  }
  box(flipCarriage, steel, [0, 0, 0], [0.116, 0.018, 0.049], 0.003)
  box(flipCarriage, rubber, [0, 0.011, 0], [0.111, 0.009, 0.046])
  box(flipCarriage, die, [0, 0.0155, 0], [0.108, 0.001, 0.042])
  box(plunger, enamel, [0, 0, 0], [0.164, 0.022, 0.071], 0.005)
  cylinder(plunger, steel, [0, 0.043, 0], 0.014, 0.072)
  cylinder(plunger, enamel, [0, 0.015, 0], 0.024, 0.014)
  oval(plunger, enamel, [0, 0.087, 0], [0.048, 0.031, 0.038])
  const stampShadow = contact(parent, [0, desktop + 0.0004, 0], 0.27, 0.17, 0.6)
  function press(depth: number) {
    plunger.position.y = 0.123 - depth * compression
    flipCarriage.rotation.x = Math.PI * T.MathUtils.smoothstep(depth, 0.1, 0.79)
    flipCarriage.position.y =
      0.061 - 0.027 * depth - 0.018 * T.MathUtils.smoothstep(depth, 0.72, 1)
    stampShadow.position.x = stampRoot.position.x
    stampShadow.position.z = stampRoot.position.z
    stampShadow.material.opacity = 0.6 * Math.exp(-24 * (stampRoot.position.y - desktop))
  }
  return { stampRoot, plunger, flipCarriage, press }
}

function createDrawer(parent: T.Group, steel: T.Material) {
  const drawer = joint(parent, 'drawer', [-0.25, desktop - 0.105, drawerZ])
  box(drawer, steel, [0, 0, 0], [0.382, 0.095, 0.02], 0.004)
  box(drawer, steel, [0, -0.043, 0.23], [0.374, 0.01, 0.45])
  for (const side of [-1, 1]) {
    box(drawer, steel, [side * 0.181, 0, 0.23], [0.012, 0.08, 0.45])
  }
  box(drawer, steel, [0, 0, 0.45], [0.374, 0.08, 0.012])
  box(drawer, material(0x52585a), [-0.054, 0, -0.034], [0.15, 0.021, 0.038], 0.006)
  box(drawer, material(0x4c5354), [-0.091, -0.011, 0.118], [0.086, 0.054, 0.12], 0.004)
  const inkPad = joint(parent, 'inkPad')
  const shell = material(0x232528)
  box(inkPad, shell, [0, 0.009, 0], [0.18, 0.018, 0.1], 0.005)
  for (const side of [-1, 1]) {
    box(inkPad, shell, [side * 0.0875, 0.02, 0], [0.005, 0.006, 0.1], 0.001)
    box(inkPad, shell, [0, 0.02, side * 0.048], [0.17, 0.006, 0.004], 0.001)
  }
  box(inkPad, material(ink), [0, 0.02, 0], [0.17, 0.006, 0.092], 0.002)
  const lid = joint(inkPad, 'lid', [0, padHeight, 0.05])
  box(lid, shell, [0, 0.004, -0.05], [0.18, 0.008, 0.1], 0.004)
  box(lid, material(0x49444b), [0, 0, -0.05], [0.156, 0.001, 0.077], 0.0004)
  box(lid, steel, [0, 0.004, -0.102], [0.052, 0.006, 0.008], 0.002)
  cylinder(inkPad, steel, [0, padHeight, 0.05], 0.005, 0.138).rotation.z = Math.PI / 2
  return { drawer, inkPad, lid }
}

function createTop(parent: T.Group) {
  const top = joint(parent, 'desktop', [0, desktop, 0])
  const rim = material(0xb0b6b6, { metalness: 0.33, roughness: 0.4 })
  const inside = material(0x14191a)
  const outline = new T.Shape()
  outline.moveTo(-0.95, -0.435)
  outline.lineTo(0.95, -0.435)
  outline.lineTo(0.95, 0.435)
  outline.lineTo(-0.95, 0.435)
  outline.closePath()
  for (const x of [-0.64, 0.64]) {
    const slot = joint(top, x > 0 ? 'incoming' : 'outgoing', [x, 0, 0.319])
    const hole = new T.Path()
    hole.moveTo(x - 0.207, -0.348)
    hole.lineTo(x - 0.207, -0.29)
    hole.lineTo(x + 0.207, -0.29)
    hole.lineTo(x + 0.207, -0.348)
    hole.closePath()
    outline.holes.push(hole)
    box(slot, inside, [0, -0.022, 0], [0.416, 0.008, 0.062])
    for (const side of [-1, 1]) {
      box(slot, rim, [0, 0, side * 0.032], [0.444, 0.004, 0.016], 0.002)
      box(slot, rim, [side * 0.214, 0, 0], [0.016, 0.004, 0.061])
      box(slot, inside, [0, -0.01, side * 0.026], [0.412, 0.02, 0.005])
    }
  }
  const slab = new T.ExtrudeGeometry(outline, {
    depth: 0.042,
    bevelThickness: 0.002,
    bevelSize: 0.002,
    bevelSegments: 3,
  })
  mesh(
    top,
    slab,
    material(0x92999a, { roughness: 0.5, metalness: 0.12 }),
    [0, -0.044, 0],
  ).rotation.x = -Math.PI / 2
}

function serviceBay(parent: T.Group, steel: T.Material, trim: T.Material, x: number) {
  const tray = joint(parent, x > 0 ? 'feeder' : 'output', [x, 0.497, -0.403])
  box(tray, steel, [0, 0.026, 0], [0.378, 0.184, 0.02], 0.005)
  box(tray, trim, [0, 0.06, -0.023], [0.149, 0.027, 0.032], 0.005)
  box(tray, steel, [0, -0.055, 0.235], [0.369, 0.016, 0.464])
  for (const side of [-1, 1]) {
    box(tray, trim, [side * 0.181, -0.025, 0.234], [0.012, 0.067, 0.459])
  }
  const stack = joint(tray, 'paperStack', [0, -0.047, 0.222])
  const handle = joint(tray, 'pull', [0, 0.061, -0.042])
  function slide(open: number) {
    tray.position.z = -0.403 - 0.438 * open
  }
  return { stack, handle, slide }
}

export function createDesk(scene: T.Scene) {
  const desk = joint(scene, 'desk')
  const enamel = texture(512, 512, (ctx) => {
    const shade = ctx.createLinearGradient(0, 0, 0, 512)
    shade.addColorStop(0, '#acacac')
    shade.addColorStop(0.075, '#f1f1f1')
    shade.addColorStop(0.24, '#fbfbfb')
    shade.addColorStop(1, '#ececec')
    ctx.fillStyle = shade
    ctx.fillRect(0, 0, 512, 512)
    ctx.fillStyle = '#1416160d'
    for (let i = 0; i < 30000; i++) {
      ctx.fillRect(Math.random() * 512, Math.random() * 512, 1, 1.5)
    }
  })
  const steel = material(0x898d8d, { metalness: 0.13, map: enamel })
  const trim = material(0x53595a)
  for (const x of [-0.685, 0.685]) {
    box(desk, steel, [x, 0.43, 0], [0.464, 0.602, 0.786], 0.009)
    for (const side of [-1, 1]) {
      box(desk, trim, [x + side * 0.196, 0.429, 0.394], [0.003, 0.58, 0.002])
    }
    box(desk, trim, [x, 0.157, 0.394], [0.392, 0.003, 0.002])
    box(desk, trim, [x, 0.136, 0], [0.45, 0.03, 0.768])
    contact(desk, [x, 0.002, 0], 1.04, 1.5, 0.56)
    for (const z of [-0.358, 0.358]) {
      for (const side of [-1, 1]) {
        const foot = x + side * 0.192
        box(desk, steel, [foot, 0.075, z], [0.05, 0.15, 0.05], 0.004)
        box(desk, trim, [foot, 0.009, z], [0.05, 0.018, 0.05], 0.004)
        contact(desk, [foot, 0.001, z], 0.2, 0.19, 0.8)
      }
    }
  }
  box(desk, steel, [0, 0.532, 0.347], [0.922, 0.399, 0.034], 0.006)
  box(desk, trim, [0.44, 0.716, 0], [0.972, 0.03, 0.804])
  box(desk, trim, [-0.69, 0.716, 0], [0.47, 0.03, 0.804])
  contact(desk, [0, 0.001, 0], 3.5, 2.1, 0.67)
  const service = joint(desk, 'maintenance', [0.385, 0.687, -0.361])
  box(service, steel, [0, 0, 0], [0.092, 0.036, 0.086], 0.005)
  cylinder(service, trim, [0, -0.021, 0], 0.031, 0.01)
  const button = cylinder(service, material(0x9a3725), [0, -0.032, 0], 0.022, 0.016)
  createTop(desk)
  const feeder = serviceBay(desk, steel, trim, 0.685)
  const output = serviceBay(desk, steel, trim, -0.685)
  return { desk, button, feeder, output, ...createDrawer(desk, steel), ...createStamp(desk) }
}
