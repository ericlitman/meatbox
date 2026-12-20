import * as T from 'three'
import { box, contact, cylinder, joint, material, mesh, oval, sculpt, texture } from './model'
import { backWall } from './room'

function poster(scene: T.Scene) {
  const frame = joint(scene, 'poster', [-1.88, 1.91, backWall + 0.027])
  box(frame, material(0x212326), [0, 0, 0], [0.614, 0.842, 0.047], 0.006)
  const print = texture(768, 1120, (ctx) => {
    ctx.fillStyle = '#edece4'
    ctx.fillRect(0, 0, 768, 1120)
    ctx.fillStyle = '#17191c'
    ctx.textAlign = 'center'
    ctx.font = '760 174px Archivo'
    ctx.scale(0.58, 1)
    const lines = ['THE BEATINGS', 'WILL NOT', 'STOP UNTIL', 'MORALE', 'IMPROVES.']
    lines.forEach((line, i) => ctx.fillText(line, 384 / 0.58, 224 + 188 * i, 1130))
  })
  print.minFilter = T.LinearMipmapNearestFilter
  mesh(frame, new T.PlaneGeometry(0.559, 0.786), material(0xffffff, { map: print }), [0, 0, 0.024])
  contact(frame, [0.006, -0.032, -0.026], 1.03, 1.33, 0.44).rotation.x = 0
  return frame
}

function clock(scene: T.Scene) {
  const clock = joint(scene, 'clock', [-0.25, 2.33, backWall + 0.038])
  const ink = material(0x18191c)
  cylinder(clock, ink, [0, 0, 0], 0.218, 0.071).rotation.x = Math.PI / 2
  cylinder(clock, material(0xf9f8f3), [0, 0, 0.032], 0.197, 0.013).rotation.x = Math.PI / 2
  for (let i = 0; i < 12; i++) {
    const mark = joint(clock, 'tick')
    mark.rotation.z = (i * Math.PI) / 6
    box(mark, ink, [0, 0.161, 0.04], [i % 3 ? 0.006 : 0.009, 0.035, 0.002])
  }
  function hand(name: string, turns: number, length: number, width: number, z: number) {
    const pivot = joint(clock, name, [0, 0, z])
    pivot.rotation.z = -turns * 2 * Math.PI
    box(pivot, ink, [0, (length - 0.031) / 2, 0], [width, length + 0.031, 0.003])
    return pivot
  }
  cylinder(clock, ink, [0, 0, 0.053], 0.014, 0.02).rotation.x = Math.PI / 2
  contact(clock, [0.012, -0.034, -0.037], 0.69, 0.69, 0.65).rotation.x = 0
  return {
    hourHand: hand('hourHand', (3 + 20 / 60) / 12, 0.102, 0.014, 0.044),
    minuteHand: hand('minuteHand', 20 / 60, 0.161, 0.009, 0.048),
    secondHand: hand('secondHand', 0, 0.174, 0.004, 0.052),
  }
}

function cooler(scene: T.Scene) {
  const unit = joint(scene, 'cooler', [0.91, 0, backWall + 0.34])
  const ivory = material(0xdadcd9)
  const inset = material(0x94999b)
  const porcelain = material(0xfafbf9, { roughness: 0.32 })
  box(unit, inset, [0, 0.027, 0], [0.361, 0.054, 0.368])
  box(unit, ivory, [0, 0.506, 0], [0.408, 0.966, 0.324], 0.024)
  box(unit, ivory, [0, 0.245, 0.157], [0.405, 0.441, 0.113], 0.012)
  box(unit, ivory, [0, 0.916, 0.157], [0.405, 0.14, 0.113], 0.012)
  box(unit, inset, [0, 0.653, 0.164], [0.343, 0.39, 0.008])
  box(unit, inset, [0, 0.475, 0.189], [0.332, 0.02, 0.088], 0.005)
  const taps = []
  for (const side of [-1, 1]) {
    box(unit, ivory, [side * 0.185, 0.656, 0.181], [0.036, 0.397, 0.066], 0.005)
    const x = side * 0.076
    cylinder(unit, porcelain, [x, 0.739, 0.218], 0.014, 0.082)
    cylinder(unit, porcelain, [x, 0.76, 0.19], 0.02, 0.074).rotation.x = Math.PI / 2
    taps.push(
      box(
        unit,
        material(side < 0 ? 0xb52f25 : 0x2a609e),
        [x, 0.79, 0.224],
        [0.04, 0.025, 0.068],
        0.008,
      ),
    )
  }
  cylinder(unit, inset, [0, 0.99, 0], 0.141, 0.028)
  const plastic = material(0x93b5cb, {
    transparent: true,
    opacity: 0.4,
    roughness: 0.15,
    depthWrite: false,
    side: T.DoubleSide,
  })
  const water = material(0x6d99b5, {
    transparent: true,
    opacity: 0.67,
    depthWrite: false,
    roughness: 0.21,
  })
  const jug = joint(unit, 'jug', [0, 1, 0])
  sculpt(jug, plastic, [
    [0, 0.064, 0.064],
    [0.026, 0.084, 0.084],
    [0.056, 0.158, 0.158],
    [0.087, 0.18, 0.18],
    [0.119, 0.18, 0.18],
    [0.129, 0.166, 0.166],
    [0.201, 0.166, 0.166],
    [0.215, 0.181, 0.181],
    [0.242, 0.181, 0.181],
    [0.254, 0.166, 0.166],
    [0.409, 0.166, 0.166],
    [0.421, 0.179, 0.179],
    [0.455, 0.179, 0.179],
    [0.474, 0.169, 0.169],
    [0.485, 0.146, 0.146],
    [0.485, 0, 0],
  ])
  cylinder(jug, water, [0, 0.209, 0], 0.165, 0.278)
  cylinder(jug, plastic, [0, 0.35, 0], 0.166, 0.008)
  for (const y of [0.095, 0.225, 0.443]) {
    oval(jug, plastic, [0, y, 0], [0.183, 0.026, 0.183])
  }
  const glint = material(0xe5f3ff, { transparent: true, opacity: 0.49 })
  for (const y of [0.093, 0.225, 0.451]) {
    oval(jug, glint, [-0.059, y + 0.012, 0.168], [0.031, 0.006, 0.004]).rotation.y = -0.33
  }
  oval(jug, glint, [0.036, 0.475, 0.154], [0.047, 0.006, 0.006])
  const cups = joint(unit, 'dispenser', [0.274, 0.763, 0.07])
  cylinder(cups, plastic, [0, 0, 0], 0.065, 0.476)
  cylinder(cups, ivory, [0, 0.24, 0], 0.068, 0.024)
  cylinder(cups, inset, [0, -0.187, 0], 0.073, 0.093)
  for (let i = 0; i < 20; i++) {
    const y = -0.229 + i * 0.016
    cylinder(cups, porcelain, [0, y, 0], 0.049, 0.01)
    cylinder(cups, ivory, [0, y - 0.047, 0], 0.045, 0.088, 0.031)
  }
  contact(unit, [0, 0.002, 0], 1.14, 0.94, 0.59)
  contact(unit, [0, 0.004, 0], 0.66, 0.64, 0.74)
  contact(unit, [0, 0.55, -0.337], 1, 2.2, 0.54).rotation.x = 0
  const waste = joint(unit, 'discardedCups')
  const starters = [
    [-0.38, 0.38, 1],
    [-0.17, 0.57, 2.6],
    [0.18, 0.36, 0.6],
    [0.37, 0.24, 2],
    [0.27, 0.75, 4.6],
  ]
  for (const [x, z, angle] of starters) {
    const cup = crumpledCup(angle)
    mesh(waste, cup, ivory, [x, 0.039, z]).rotation.y = angle
    contact(waste, [x, 0.003, z], 0.21, 0.16, 0.8)
  }
  return { unit, waste, starterCount: starters.length, coldTap: taps[1] }
}

export function crumpledCup(angle: number) {
  const cup = new T.DodecahedronGeometry(0.05, 1)
  const p = cup.attributes.position
  for (let i = 0; i < p.count; i++) {
    const fold = 1 + 0.21 * Math.sin(120 * p.getX(i) + 63 * p.getZ(i) + angle)
    p.setXYZ(i, p.getX(i) * fold, p.getY(i) * fold * 0.77, p.getZ(i) * fold * 1.17)
  }
  cup.computeVertexNormals()
  return cup
}

export function createProps(scene: T.Scene) {
  return { frame: poster(scene), ...clock(scene), ...cooler(scene) }
}
