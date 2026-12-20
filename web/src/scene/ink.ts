import * as T from 'three'
import { desktop, ink } from './desk'
import { texture, type Point } from './model'

const verdicts = ['APPROVED', 'DENIED', 'FINE', 'WHATEVER', 'SURE', 'NOTED']

let remaining: string[] = []
let previous: string

export function randomVerdict() {
  if (!remaining.length) remaining = verdicts.slice()
  const choices = remaining.filter((word) => word !== previous)
  previous = choices[T.MathUtils.randInt(0, choices.length - 1)]
  remaining.splice(remaining.indexOf(previous), 1)
  return previous
}

export function impression(word: string) {
  return texture(512, 192, (ctx) => {
    ctx.strokeStyle = ctx.fillStyle = ink
    ctx.lineWidth = 19
    ctx.strokeRect(12, 12, 488, 168)
    ctx.font = '900 157px Archivo'
    ctx.textAlign = 'center'
    ctx.fillText(word, 256, 151, 446)
    for (let i = 0; i < 850; i++) {
      ctx.clearRect(Math.random() * 512, Math.random() * 192, 3, 3)
    }
  })
}

function foreheadDecal() {
  const patch = new T.PlaneGeometry(0.154, 0.046, 24, 6)
  const vertices = patch.attributes.position
  for (let i = 0; i < vertices.count; i++) {
    const x = vertices.getX(i)
    const y = vertices.getY(i) + 0.09 + x * 0.05
    const high = y > 0.089
    const t = (y - 0.089) / (high ? 0.061 : 0.065)
    const width = 0.14 + t * (high ? -0.018 : 0.006)
    const depth = 0.138 + t * (high ? -0.023 : 0.002)
    const center = -0.011 - t * (high ? 0.004 : 0.007)
    vertices.setXYZ(i, x, y, center + depth * Math.sqrt(1 - (x / width) ** 2) + 0.001)
  }
  return patch
}

export function createInkMarks(head: T.Group, desk: T.Group) {
  const decals = new Map(verdicts.map((word) => [word, impression(word)]))
  const initial = decals.get(verdicts[0])!
  function mark(parent: T.Group, geometry: T.BufferGeometry, map: T.Texture) {
    const surface = new T.MeshBasicMaterial({ map, transparent: true, depthWrite: false })
    const print = new T.Mesh(geometry, surface)
    parent.add(print)
    print.visible = false
    surface.opacity = 0
    let age = Infinity
    return {
      print,
      hit() {
        age = 0
      },
      update(dt: number, fade: number, end: number, strength = 1) {
        age += dt
        surface.opacity = strength * (1 - T.MathUtils.smoothstep(age, fade, end))
        print.visible = surface.opacity > 0
      },
    }
  }
  const forehead = mark(head, foreheadDecal(), initial)
  const prints = Array.from({ length: 5 }, () =>
    mark(desk, new T.PlaneGeometry(0.116, 0.047), initial),
  )
  let index = 0
  return {
    forehead() {
      forehead.print.material.map = decals.get(randomVerdict())!
      forehead.hit()
    },
    opacity: () => forehead.print.material.opacity,
    desk([x, , z]: Point, yaw: number) {
      const spot = prints[index++ % prints.length]
      spot.print.position.set(x, desktop + 0.0007, z)
      spot.print.material.map = decals.get(randomVerdict())!
      spot.print.rotation.set(-Math.PI / 2, yaw + Math.PI, 0, 'YXZ')
      spot.hit()
    },
    update(dt: number) {
      forehead.update(dt, 25, 33)
      for (const spot of prints) spot.update(dt, 6, 21, 0.76)
    },
  }
}
