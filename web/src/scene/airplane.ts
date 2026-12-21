import * as T from 'three'
import { floorMotion, halfSpan, nose, tail, trackShoes, wingStart } from './floorPhysics'
import { emitCue } from './cues'
import { contact, material, mesh } from './model'
import { pageY, workZ, type createPaperFeed } from './paper'
import { restLeft, restRight, type createRitual } from './ritual'

const { lerp, smoothstep } = T.MathUtils

function foldedPaper(scene: T.Scene) {
  const geometry = new T.BufferGeometry()
  const vertices = new T.BufferAttribute(new Float32Array(10 * 3), 3)
  geometry.setAttribute('position', vertices)
  geometry.setIndex([0, 1, 2, 1, 3, 2, 2, 3, 4, 3, 5, 4, 4, 5, 6, 5, 7, 6, 6, 7, 8, 7, 9, 8])
  const paper = material(0xfffdf7, { side: T.DoubleSide, flatShading: true })
  const plane = mesh(scene, geometry, paper, [0, 0, 0])
  const shadow = contact(scene, [0, 0.003, 0], 0.61, 0.32, 0)
  plane.visible = false
  function crease(corners: number, wings: number) {
    for (const side of [-1, 1]) {
      const offset = 4 + side * 4
      const inset = 4 + side * 2
      vertices.setXYZ(offset, lerp(nose, wingStart, corners), 0.046 * wings, side * halfSpan)
      vertices.setXYZ(offset + 1, tail, 0.044 * wings, side * halfSpan)
      vertices.setXYZ(inset, nose, 0, side * lerp(0.055, 0.002, corners))
      vertices.setXYZ(inset + 1, tail, 0, side * lerp(0.055, 0.019, wings))
    }
    vertices.setXYZ(4, nose, 0, 0)
    vertices.setXYZ(5, tail, -0.061 * wings, 0)
    vertices.needsUpdate = true
    geometry.computeVertexNormals()
    geometry.computeBoundingSphere()
  }
  function land() {
    const vertex = new T.Vector3()
    let bottom = 0
    for (let i = 0; i < vertices.count; i++) {
      vertex.fromBufferAttribute(vertices, i).applyQuaternion(plane.quaternion)
      bottom = Math.min(bottom, vertex.y)
    }
    plane.position.y = 0.002 - bottom
    shadow.position.set(plane.position.x, 0.003, plane.position.z)
    shadow.rotation.set(-Math.PI / 2, plane.rotation.y, 0, 'YXZ')
    shadow.material.opacity = 0.46
  }
  return { plane, shadow, crease, land }
}

type Craft = ReturnType<typeof foldedPaper>

export function createAirplane(
  scene: T.Scene,
  papers: ReturnType<typeof createPaperFeed>,
  ritual: ReturnType<typeof createRitual>,
) {
  const { move } = ritual
  const wreckage: (Craft & ReturnType<typeof floorMotion>)[] = []
  const recycled: Craft[] = []
  let track = trackShoes()

  function update(dt: number, feet: T.Group[]) {
    const shoes = track(feet, dt)
    for (const craft of wreckage) craft.update(dt, shoes)
  }

  function collect(craft: (typeof wreckage)[number]) {
    const index = wreckage.indexOf(craft)
    if (index < 0) return
    wreckage.splice(index, 1)
    if (!wreckage.length) track = trackShoes()
    craft.plane.visible = false
    craft.plane.scale.setScalar(1)
    craft.shadow.scale.setScalar(1)
    craft.shadow.material.opacity = 0
    recycled.push(craft)
  }

  function* perform() {
    if (!papers.state().queueCount) papers.spawnPapers(1)
    let sheet = papers.take('firstAvailable')
    while (!sheet) {
      yield move('awaitSheet', 0.08, {})
      sheet = papers.take('firstAvailable')
    }
    const craft = recycled.pop() ?? foldedPaper(scene)
    const { plane, shadow, crease, land } = craft
    const driftX = T.MathUtils.randFloatSpread(0.28)
    const driftZ = T.MathUtils.randFloatSpread(0.24)
    const driftYaw = T.MathUtils.randFloatSpread(0.26)
    yield move(
      'grabSheet',
      0.75,
      {
        left: [sheet.x - 0.09, sheet.y + 0.024, sheet.z - 0.167, 0.32, 0],
        right: restRight,
        turn: 0.28,
        lean: 0.112,
        look: 0.61,
      },
      0.08,
    )
    emitCue('paperSlide')
    yield move(
      'slideSheet',
      0.86,
      {
        left: [0.146, pageY + 0.025, -0.154, -0.33, 0],
        right: [-0.146, pageY + 0.025, -0.154, 0.33, 0],
        turn: 0,
        lean: 0.073,
        look: 0,
      },
      0,
      (t) => sheet.slide(t),
    )
    papers.release()
    yield move(
      'holdSheet',
      0.88,
      {
        left: [0.173, 1.001, -0.106, -0.88, 0.52],
        right: [-0.173, 1.001, -0.106, 0.88, 0.52],
        lean: 0.014,
        nod: 0.05,
      },
      0,
      (t) => {
        sheet.page.position.y = lerp(pageY, 1.035, t)
        sheet.page.position.z = lerp(workZ, -0.01, t)
        sheet.page.rotation.set(0.31 * t, lerp(sheet.angle, Math.PI / 2, t), 0, 'XYZ')
      },
    )
    yield move('considerSheet', 0.63, {})
    sheet.dispose()
    shadow.material.opacity = 0
    plane.scale.setScalar(1)
    plane.visible = true
    plane.position.set(0, 1.035, -0.01)
    plane.rotation.set(0.31, 0, 0)
    crease(0, 0)
    emitCue('paperFold')
    yield move(
      'foldCorners',
      0.54,
      {
        right: [-0.083, 1.065, -0.095, 0.58, 0.45],
        tilt: 0.095,
      },
      0.027,
      (t) => crease(t, 0),
    )
    emitCue('paperFold')
    yield move(
      'foldWings',
      0.49,
      {
        left: [0.106, 1.075, -0.114, -0.56, 0.37],
        right: [-0.002, 0.989, -0.071, 0, 0.81],
        tilt: 0,
      },
      0,
      (t) => {
        crease(1, t)
        plane.rotation.x = 0.31 * (1 - t)
      },
    )
    yield move(
      'takeAim',
      0.91,
      {
        right: [-0.334, 1.181, -0.183, 0, 0.79],
        left: restLeft,
        nod: -0.29,
        lean: -0.09,
        turn: -0.35,
        look: -0.84,
      },
      0,
      (t) => {
        plane.position.set(-0.347 * t, 1.035 + 0.197 * t, -0.01 - 0.114 * t)
        plane.rotation.set(0.17 * t, 0.22 * t, -0.2 * t, 'YZX')
      },
    )
    yield move(
      'throw',
      0.28,
      {
        right: [-0.621, 1.254, -0.069, -1.27, 0],
        lean: 0.101,
        turn: -0.68,
        look: -1,
      },
      0,
      (t) => {
        plane.position.set(-0.347 - 0.349 * t, 1.232 + 0.128 * t, -0.124 + 0.092 * t)
      },
    )
    emitCue('paperWhoosh')
    yield move(
      'glide',
      1.52,
      {
        right: [-0.431, 0.918, -0.173, -0.38, 0.17],
        nod: -0.36,
      },
      0,
      (_, p) => {
        const travel = 1 - (1 - p) ** 1.6
        plane.position.set(
          -0.696 - (1.54 - driftX) * travel,
          1.36 + 0.24 * Math.sin(p * 2.33),
          -0.032 + (0.26 + driftZ) * travel - 1.24 * travel ** 2,
        )
        plane.rotation.set(
          0.17 + 0.34 * Math.sin(Math.PI * p),
          0.22 - (0.77 - driftYaw) * travel,
          -0.2 + 0.34 * p,
          'YZX',
        )
      },
    )
    yield move('stall', 0.65, { nod: 0.24 }, 0, (_, p) => {
      plane.position.x = -2.236 + driftX - 0.133 * p
      plane.rotation.z = 0.14 + 1.13 * smoothstep(p, 0, 0.82)
      plane.rotation.x = 0.17 - 0.4 * p
      land()
      const floor = plane.position.y
      plane.position.y = lerp(1.36 + 0.24 * Math.sin(2.33), floor, p * p)
      shadow.material.opacity *= p ** 5
    })
    emitCue('paperFlop')
    yield move('crash', 0.39, { tilt: -0.097 }, 0, (t) => {
      plane.position.x = -2.369 + driftX + 0.154 * t
      plane.rotation.z = lerp(1.27, 0.154, t)
      plane.rotation.x = -0.23 * (1 - t)
      land()
    })
    wreckage.push({ ...craft, ...floorMotion(plane, shadow) })
    yield move('observeWreck', 0.66, {})
    emitCue('airplaneVerdict')
    yield move('defeat', 1.46, { right: restRight, turn: -0.105, look: -0.47, nod: 0.37, sigh: 1 })
  }

  return { perform, wreckage, update, collect, count: () => wreckage.length }
}
